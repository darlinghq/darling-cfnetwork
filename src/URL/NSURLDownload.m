/* Darling, Andrew Hyatt, 2018 */
/* Copyright (C) 2026 Lubos Dolezel */

// NSURLDownload loads its request with an NSURLConnection and writes what comes in to a file. It is built for the ppc
// slice too: manual reference counting, no blocks, no literals.
//
// Where the documentation leaves the behaviour open, a QUIRK: comment tells what macOS 26.7.3 does.
// The delegate is only asked about decoding gzip files; MacBinary and BinHex files are kept as they are.

#import <Foundation/Foundation.h>
#import <Foundation/NSURLDownload.h>
#import "NSURLConnectionInternal.h"
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

// The keys of the resume data, a property list, as macOS names them.
static NSString *const kResumeBytesReceived = @"NSURLDownloadBytesReceived";
static NSString *const kResumeEntityTag = @"NSURLDownloadEntityTag";
static NSString *const kResumeModificationDate = @"NSURLDownloadServerModificationDate";
static NSString *const kResumeURL = @"NSURLDownloadURL";

@interface NSURLDownload (NSURLDownloadLoading)
- (id)_initWithRequest:(NSURLRequest *)request delegate:(id)delegate directory:(NSString *)directory;
@end

// The state of a download, and the delegate of its connection. It is retained by the connection while that loads, and
// keeps the download and its delegate until the download ends.
@interface _NSURLDownloadInternalState : NSObject {
@public
    NSURLDownload *download;        // retained while active
    id delegate;                    // retained while active
    BOOL active;
    NSURLRequest *request;
    NSURLConnection *connection;
    NSThread *thread;               // where the delegate is called
    BOOL tookOver;                  // the connection was started by another client
    NSMutableArray *events;         // invocations for that thread, in order; guarded by @synchronized (self)

    NSURLResponse *response;
    NSString *directory;            // of the suggested file name, for a download without a destination
    NSString *destination;          // as asked for
    BOOL allowOverwrite;
    NSString *path;                 // of the file created
    int fd;
    BOOL deletesFileUponFailure;
    long long received;             // bytes of the source data that are in the file

    BOOL awaitingDestination;       // the delegate was asked and has not set one yet
    NSMutableData *held;            // what came in meanwhile
    BOOL bodyComplete;

    BOOL resuming;

    BOOL decoding;                  // the gzip source data is decoded into the file
    BOOL inflating;
    z_stream inflater;
}
@end

// A delegate may set the destination after it was asked (WebKit asks its client in a later turn of the run loop). The
// body is held in memory meanwhile, up to a size, and at its end for a short time.
#define HELD_BODY_MAX (16 * 1024 * 1024)
#define DESTINATION_GRACE 0.25

static NSString *temporaryName(void)
{
    static const char letters[] = "abcdefghijklmnopqrstuvwxyz0123456789";
    char name[9];
    int i;
    for (i = 0; i < 8; i++)
        name[i] = letters[arc4random() % (sizeof(letters) - 1)];
    name[8] = 0;
    return [NSString stringWithUTF8String:name];
}

static BOOL isGzipType(NSString *type)
{
    return [type caseInsensitiveCompare:@"application/x-gzip"] == NSOrderedSame
        || [type caseInsensitiveCompare:@"application/gzip"] == NSOrderedSame;
}

@implementation _NSURLDownloadInternalState

- (id)init
{
    self = [super init];
    if (self != nil) {
        fd = -1;
        deletesFileUponFailure = YES;
        thread = [[NSThread currentThread] retain];
    }
    return self;
}

- (void)dealloc
{
    if (fd >= 0)
        close(fd);
    if (inflating)
        inflateEnd(&inflater);
    [request release];
    [connection release];
    [thread release];
    [response release];
    [directory release];
    [destination release];
    [path release];
    [held release];
    [events release];
    [super dealloc];
}

#pragma mark The end of the download

// The download is over: nothing more is sent, and it no longer keeps itself and its delegate alive.
- (void)deactivate
{
    if (!active)
        return;
    active = NO;
    if (fd >= 0) {
        close(fd);
        fd = -1;
    }
    [[self retain] autorelease];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    // the connection keeps its delegate, this object
    [connection autorelease];
    connection = nil;
    [delegate autorelease];
    delegate = nil;
    [download autorelease];
    download = nil;
}

- (NSError *)errorWithCode:(NSInteger)code
{
    NSURL *URL = [response URL] != nil ? [response URL] : [request URL];
    NSMutableDictionary *information = [NSMutableDictionary dictionary];
    if (URL != nil) {
        [information setObject:URL forKey:NSURLErrorFailingURLErrorKey];
        [information setObject:[URL absoluteString] forKey:NSURLErrorFailingURLStringErrorKey];
    }
    return [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:information];
}

- (void)failWithError:(NSError *)error
{
    id target = [[delegate retain] autorelease];
    NSURLDownload *sender = [[download retain] autorelease];
    if (!active)
        return;
    [connection cancel];
    [self deactivate];
    if (path != nil && deletesFileUponFailure)
        unlink([path fileSystemRepresentation]);
    if ([target respondsToSelector:@selector(download:didFailWithError:)])
        [target download:sender didFailWithError:error];
}

#pragma mark The file

// Opens a new file at the path wanted, or next to it when that exists and is to be kept.
// QUIRK: the file is then named with "-1", "-2", ... before its extension. The documentation only says that a unique name
// is made. Evidence: black-box observation on macOS 26.7.3 (tier 2). Test: nsurldownload.m, "quirk: an existing file ...".
- (BOOL)createFileAt:(NSString *)wanted overwrite:(BOOL)overwrite
{
    NSString *base = [wanted stringByDeletingPathExtension];
    NSString *extension = [wanted pathExtension];
    NSString *candidate = wanted;
    unsigned suffix = 0;

    if (overwrite) {
        unlink([wanted fileSystemRepresentation]);
    }
    while ((fd = open([candidate fileSystemRepresentation], O_WRONLY | O_CREAT | O_EXCL, 0666)) < 0) {
        if (errno != EEXIST || overwrite || suffix == INT_MAX)
            return NO;
        candidate = [NSString stringWithFormat:@"%@-%u", base, ++suffix];
        if ([extension length] != 0)
            candidate = [candidate stringByAppendingPathExtension:extension];
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    path = [candidate copy];
    return YES;
}

- (BOOL)createDestination
{
    BOOL created;
    if (destination != nil) {
        created = [self createFileAt:destination overwrite:allowOverwrite];
    } else if (directory != nil) {
        NSString *name = [response suggestedFilename];
        created = [self createFileAt:[directory stringByAppendingPathComponent:(name != nil ? name : @"Unknown")] overwrite:NO];
    } else {
        // QUIRK: the download goes on without a destination, to a file with a made-up name in the temporary directory;
        // the documentation asks the delegate to set one. Evidence: black-box observation on macOS 26.7.3 (tier 2).
        // Test: nsurldownload.m, "quirk: no destination ...".
        created = [self createFileAt:[NSTemporaryDirectory() stringByAppendingPathComponent:temporaryName()] overwrite:NO];
    }
    if (!created) {
        [self failWithError:[self errorWithCode:NSURLErrorCannotOpenFile]];
        return NO;
    }
    if ([delegate respondsToSelector:@selector(download:didCreateDestination:)])
        [delegate download:download didCreateDestination:path];
    return active;
}

- (BOOL)writeBytes:(const void *)bytes length:(size_t)length
{
    const char *next = bytes;
    while (length > 0) {
        ssize_t written = write(fd, next, length);
        if (written < 0 && errno == EINTR)
            continue;
        if (written <= 0)
            return NO;
        next += written;
        length -= (size_t)written;
    }
    return YES;
}

// Decodes and writes; *produced is the number of bytes written.
- (NSInteger)inflateBytes:(const void *)bytes length:(size_t)length produced:(NSUInteger *)produced
{
    unsigned char output[16384];
    int status = Z_OK;
    inflater.next_in = (Bytef *)bytes;
    inflater.avail_in = (uInt)length;
    *produced = 0;
    do {
        if (!inflating) {
            if (inflater.avail_in == 0)
                break;
            // 32: the gzip or zlib header tells the format; a file may hold several gzip members
            if (inflateInit2(&inflater, 15 + 32) != Z_OK)
                return NSURLErrorDownloadDecodingFailedToComplete;
            inflating = YES;
        }
        inflater.next_out = output;
        inflater.avail_out = sizeof(output);
        status = inflate(&inflater, Z_NO_FLUSH);
        if (status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR)
            return NSURLErrorDownloadDecodingFailedMidStream;
        if (![self writeBytes:output length:sizeof(output) - inflater.avail_out])
            return NSURLErrorCannotWriteToFile;
        *produced += sizeof(output) - inflater.avail_out;
        if (status == Z_STREAM_END) {
            Bytef *next = inflater.next_in;
            uInt left = inflater.avail_in;
            inflateEnd(&inflater);
            memset(&inflater, 0, sizeof(inflater));
            inflating = NO;
            inflater.next_in = next;
            inflater.avail_in = left;
        }
    } while (inflater.avail_in > 0 || (inflating && inflater.avail_out == 0));
    return 0;
}

#pragma mark Events of the load

- (void)handleResponse:(NSURLResponse *)newResponse
{
    NSString *suggested;
    NSInteger status = [newResponse isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)newResponse statusCode] : 0;
    if (!active)
        return;
    [newResponse retain];
    [response release];
    response = newResponse;

    // QUIRK: a response with an error status fails the download and is not shown to the delegate. 403 has a code of its
    // own; 404, 410 and 500 give NSURLErrorFileDoesNotExist. Not documented. Evidence: black-box observation on macOS
    // 26.7.3 (tier 2). Test: nsurldownload.m, "quirk: 404 ..." and "quirk: 403 ...".
    if (status >= 400) {
        NSInteger code = NSURLErrorFileDoesNotExist;
        if (status == 401)
            code = NSURLErrorUserAuthenticationRequired;
        else if (status == 403)
            code = NSURLErrorNoPermissionsToReadFile;
        [self failWithError:[self errorWithCode:code]];
        return;
    }
    if (resuming) {
        // a server that does not resume sends all of it again
        if (status != 206)
            received = 0;
        fd = open([path fileSystemRepresentation], O_WRONLY | O_CREAT, 0666);
        if (fd < 0 || ftruncate(fd, received) != 0 || lseek(fd, received, SEEK_SET) != received) {
            [self failWithError:[self errorWithCode:NSURLErrorCannotOpenFile]];
            return;
        }
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        if ([delegate respondsToSelector:@selector(download:willResumeWithResponse:fromByte:)])
            [delegate download:download willResumeWithResponse:response fromByte:received];
        return;
    }

    if ([delegate respondsToSelector:@selector(download:didReceiveResponse:)])
        [delegate download:download didReceiveResponse:response];
    if (!active)
        return;
    suggested = [response suggestedFilename];
    if (isGzipType([response MIMEType] != nil ? [response MIMEType] : @"")
        && [delegate respondsToSelector:@selector(download:shouldDecodeSourceDataOfMIMEType:)]) {
        decoding = [delegate download:download shouldDecodeSourceDataOfMIMEType:[response MIMEType]];
        if (!active)
            return;
        if (decoding && [[suggested pathExtension] caseInsensitiveCompare:@"gz"] == NSOrderedSame)
            suggested = [suggested stringByDeletingPathExtension];
    }
    if (destination == nil && [delegate respondsToSelector:@selector(download:decideDestinationWithSuggestedFilename:)]) {
        awaitingDestination = YES;
        [delegate download:download decideDestinationWithSuggestedFilename:(suggested != nil ? suggested : @"Unknown")];
        if (!active || (destination == nil && directory == nil))
            return;
        awaitingDestination = NO;
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(stopAwaitingDestination) object:nil];
    }
    [self createDestination];
}

// Goes on after the wait for a destination, with or without one.
- (void)stopAwaitingDestination
{
    NSData *body = [held autorelease];
    held = nil;
    if (!active || !awaitingDestination)
        return;
    awaitingDestination = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:_cmd object:nil];
    if (![self createDestination])
        return;
    if (body != nil)
        [self handleData:body];
    if (bodyComplete)
        [self handleFinish];
}

- (void)handleData:(NSData *)data
{
    NSUInteger length = [data length];
    if (active && awaitingDestination) {
        if (held == nil)
            held = [[NSMutableData alloc] init];
        [held appendData:data];
        if ([held length] >= HELD_BODY_MAX)
            [self stopAwaitingDestination];
        return;
    }
    if (!active || fd < 0)
        return;
    if (decoding) {
        NSInteger code = [self inflateBytes:[data bytes] length:length produced:&length];
        if (code != 0) {
            [self failWithError:[self errorWithCode:code]];
            return;
        }
    } else if (![self writeBytes:[data bytes] length:length]) {
        [self failWithError:[self errorWithCode:NSURLErrorCannotWriteToFile]];
        return;
    }
    received += [data length];
    if ([delegate respondsToSelector:@selector(download:didReceiveDataOfLength:)])
        [delegate download:download didReceiveDataOfLength:length];
}

- (void)handleFinish
{
    id target = [[delegate retain] autorelease];
    NSURLDownload *sender = [[download retain] autorelease];
    int result = 0;
    if (!active)
        return;
    if (awaitingDestination) {
        bodyComplete = YES;
        [self performSelector:@selector(stopAwaitingDestination) withObject:nil afterDelay:DESTINATION_GRACE
                      inModes:[NSArray arrayWithObject:(NSString *)kCFRunLoopCommonModes]];
        return;
    }
    if (decoding && inflating) {
        [self failWithError:[self errorWithCode:NSURLErrorDownloadDecodingFailedToComplete]];
        return;
    }
    if (fd >= 0) {
        result = close(fd);
        fd = -1;
    }
    if (result != 0) {
        [self failWithError:[self errorWithCode:NSURLErrorCannotCloseFile]];
        return;
    }
    [self deactivate];
    if ([target respondsToSelector:@selector(downloadDidFinish:)])
        [target downloadDidFinish:sender];
}

#pragma mark NSURLConnection delegate

// The delegate is called on the thread that made the download. A connection taken over from another client (WebKit)
// may deliver on a queue of its own, or before the download has begun: its messages line up behind the beginning.
- (void)performHere:(SEL)selector withObject:(id)object
{
    NSInvocation *invocation;
    if (!tookOver && [NSThread currentThread] == thread) {
        [self performSelector:selector withObject:object];
        return;
    }
    invocation = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:selector]];
    [invocation setSelector:selector];
    if ([[invocation methodSignature] numberOfArguments] > 2)
        [invocation setArgument:&object atIndex:2];
    [invocation retainArguments];
    @synchronized (self) {
        if (events == nil)
            events = [[NSMutableArray alloc] init];
        [events addObject:invocation];
    }
    [self performSelector:@selector(performEvents) onThread:thread withObject:nil waitUntilDone:NO
                    modes:[NSArray arrayWithObject:(NSString *)kCFRunLoopCommonModes]];
}

- (void)performEvents
{
    NSInvocation *invocation;
    do {
        @synchronized (self) {
            invocation = [events count] != 0 ? [[events objectAtIndex:0] retain] : nil;
            if (invocation != nil)
                [events removeObjectAtIndex:0];
        }
        [invocation invokeWithTarget:self];
        [invocation release];
    } while (invocation != nil);
}

- (BOOL)respondsToSelector:(SEL)selector
{
    if (selector == @selector(connection:didReceiveAuthenticationChallenge:))
        return [delegate respondsToSelector:@selector(download:didReceiveAuthenticationChallenge:)];
    if (selector == @selector(connection:didCancelAuthenticationChallenge:))
        return [delegate respondsToSelector:@selector(download:didCancelAuthenticationChallenge:)];
    return [super respondsToSelector:selector];
}

- (NSURLRequest *)connection:(NSURLConnection *)aConnection willSendRequest:(NSURLRequest *)newRequest
            redirectResponse:(NSURLResponse *)redirectResponse
{
    // the first request was shown to the delegate before the connection was made
    if (redirectResponse == nil || !active)
        return newRequest;
    if ([delegate respondsToSelector:@selector(download:willSendRequest:redirectResponse:)])
        newRequest = [delegate download:download willSendRequest:newRequest redirectResponse:redirectResponse];
    return newRequest;
}

- (void)connection:(NSURLConnection *)aConnection didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
{
    [delegate download:download didReceiveAuthenticationChallenge:challenge];
}

- (void)connection:(NSURLConnection *)aConnection didCancelAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
{
    [delegate download:download didCancelAuthenticationChallenge:challenge];
}

- (void)connection:(NSURLConnection *)aConnection didReceiveResponse:(NSURLResponse *)newResponse
{
    [self performHere:@selector(handleResponse:) withObject:newResponse];
}

- (void)connection:(NSURLConnection *)aConnection didReceiveData:(NSData *)data
{
    [self performHere:@selector(handleData:) withObject:data];
}

- (void)connectionDidFinishLoading:(NSURLConnection *)aConnection
{
    [self performHere:@selector(handleFinish) withObject:nil];
}

- (void)connection:(NSURLConnection *)aConnection didFailWithError:(NSError *)error
{
    [self performHere:@selector(failWithError:) withObject:error];
}

// A download is not worth the space in the cache.
- (NSCachedURLResponse *)connection:(NSURLConnection *)aConnection willCacheResponse:(NSCachedURLResponse *)cachedResponse
{
    return nil;
}

#pragma mark Starting

- (void)activateDownload:(NSURLDownload *)aDownload delegate:(id)aDelegate
{
    download = [aDownload retain];
    delegate = [aDelegate retain];
    active = YES;
}

// QUIRK: the load begins on a later turn of the run loop: -downloadDidBegin: comes after the initializer returned, then
// -download:willSendRequest:redirectResponse: with the first request and no redirect response. Not documented. Evidence:
// black-box observation on macOS 26.7.3 (tier 2). Test: nsurldownload.m, "quirk: order of the messages".
- (void)begin
{
    NSURLRequest *first = [[request retain] autorelease];
    if (!active)
        return;
    if ([delegate respondsToSelector:@selector(downloadDidBegin:)])
        [delegate downloadDidBegin:download];
    if (!active)
        return;
    if ([delegate respondsToSelector:@selector(download:willSendRequest:redirectResponse:)])
        first = [delegate download:download willSendRequest:first redirectResponse:nil];
    if (!active)
        return;
    if (first == nil) {
        [self failWithError:[self errorWithCode:NSURLErrorCancelled]];
        return;
    }
    connection = [[NSURLConnection alloc] initWithRequest:first delegate:(id)self startImmediately:NO];
    [connection scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:(NSString *)kCFRunLoopCommonModes];
    [connection start];
}

- (void)beginSoon
{
    [self performSelector:@selector(begin) withObject:nil afterDelay:0
                  inModes:[NSArray arrayWithObject:(NSString *)kCFRunLoopCommonModes]];
}

// The rest of the load of a connection that has received its response.
- (void)beginWithResponse:(NSURLResponse *)aResponse
{
    if (!active)
        return;
    if ([delegate respondsToSelector:@selector(downloadDidBegin:)])
        [delegate downloadDidBegin:download];
    [self handleResponse:aResponse];
}

- (NSData *)resumeData
{
    NSDictionary *headers;
    NSString *tag, *modified;
    NSMutableDictionary *information;
    NSString *scheme = [[request URL] scheme];

    // only what the documentation names: an HTTP download that ended early, whose file was kept, and whose server
    // identifies the version of the resource
    if (active || deletesFileUponFailure || decoding || path == nil || received == 0
        || ![response isKindOfClass:[NSHTTPURLResponse class]]
        || ([scheme caseInsensitiveCompare:@"http"] != NSOrderedSame && [scheme caseInsensitiveCompare:@"https"] != NSOrderedSame)
        || ([[request HTTPMethod] caseInsensitiveCompare:@"GET"] != NSOrderedSame))
        return nil;
    headers = [(NSHTTPURLResponse *)response allHeaderFields];
    tag = [headers objectForKey:@"ETag"];
    if (tag == nil)
        tag = [headers objectForKey:@"Etag"];
    modified = [headers objectForKey:@"Last-Modified"];
    if (tag == nil && modified == nil)
        return nil;
    information = [NSMutableDictionary dictionary];
    [information setObject:[[request URL] absoluteString] forKey:kResumeURL];
    [information setObject:[NSNumber numberWithLongLong:received] forKey:kResumeBytesReceived];
    if (tag != nil)
        [information setObject:tag forKey:kResumeEntityTag];
    if (modified != nil)
        [information setObject:modified forKey:kResumeModificationDate];
    return [NSPropertyListSerialization dataFromPropertyList:information format:NSPropertyListXMLFormat_v1_0
                                            errorDescription:NULL];
}

@end

#define STATE ((_NSURLDownloadInternalState *)_NSURLDownloadInternal)

@implementation NSURLDownload

// The resume data describes the source data, so a download that is decoded cannot be resumed in general. MacBinary and
// BinHex can (as on macOS 26.7.3).
+ (BOOL)canResumeDownloadDecodedWithEncodingMIMEType:(NSString *)MIMEType
{
    return [MIMEType isEqualToString:@"application/macbinary"] || [MIMEType isEqualToString:@"application/mac-binhex40"];
}

- (id)init
{
    self = [super init];
    if (self != nil)
        _NSURLDownloadInternal = [[_NSURLDownloadInternalState alloc] init];
    return self;
}

- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate
{
    return [self _initWithRequest:request delegate:delegate directory:nil];
}

- (id)initWithResumeData:(NSData *)resumeData delegate:(id)delegate path:(NSString *)path
{
    NSDictionary *information = resumeData == nil ? nil
        : [NSPropertyListSerialization propertyListFromData:resumeData mutabilityOption:NSPropertyListImmutable
                                                     format:NULL errorDescription:NULL];
    NSMutableURLRequest *request;
    NSString *URLString = nil, *validator;
    struct stat existing;
    long long received = 0;

    if ([information isKindOfClass:[NSDictionary class]])
        URLString = [information objectForKey:kResumeURL];
    if (![URLString isKindOfClass:[NSString class]] || [NSURL URLWithString:URLString] == nil || path == nil) {
        [self release];
        return nil;
    }
    self = [self init];
    if (self == nil)
        return nil;

    // no more than the file still has
    if (stat([path fileSystemRepresentation], &existing) == 0)
        received = [[information objectForKey:kResumeBytesReceived] longLongValue];
    if (received < 0 || received > existing.st_size)
        received = received < 0 ? 0 : existing.st_size;

    request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:URLString]];
    if (received > 0) {
        validator = [information objectForKey:kResumeEntityTag];
        if (validator == nil)
            validator = [information objectForKey:kResumeModificationDate];
        [request setValue:[NSString stringWithFormat:@"bytes=%lld-", received] forHTTPHeaderField:@"Range"];
        // a changed resource is sent whole (RFC 9110, 13.1.5)
        if (validator != nil)
            [request setValue:validator forHTTPHeaderField:@"If-Range"];
    }
    [request setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];

    STATE->request = [request copy];
    STATE->resuming = YES;
    STATE->received = received;
    STATE->path = [path copy];
    [STATE activateDownload:self delegate:delegate];
    [STATE beginSoon];
    return self;
}

- (void)dealloc
{
    [STATE release];
    [super dealloc];
}

- (void)cancel
{
    _NSURLDownloadInternalState *state = [[STATE retain] autorelease];
    if (!state->active)
        return;
    [state->connection cancel];
    [state deactivate];
    if (state->path != nil && state->deletesFileUponFailure)
        unlink([state->path fileSystemRepresentation]);
}

- (BOOL)deletesFileUponFailure
{
    return STATE->deletesFileUponFailure;
}

- (void)setDeletesFileUponFailure:(BOOL)deletesFileUponFailure
{
    STATE->deletesFileUponFailure = deletesFileUponFailure;
}

- (NSURLRequest *)request
{
    return [[STATE->request retain] autorelease];
}

- (NSData *)resumeData
{
    return [STATE resumeData];
}

// Documented to count once only: later calls, and calls after the file was made, change nothing.
- (void)setDestination:(NSString *)path allowOverwrite:(BOOL)allowOverwrite
{
    if (STATE->destination != nil || STATE->path != nil || path == nil)
        return;
    STATE->destination = [path copy];
    STATE->allowOverwrite = allowOverwrite;
    if (STATE->awaitingDestination)
        [STATE performSelector:@selector(stopAwaitingDestination) withObject:nil afterDelay:0
                       inModes:[NSArray arrayWithObject:(NSString *)kCFRunLoopCommonModes]];
}

#pragma mark SPI used by WebKit

+ (id)_downloadWithRequest:(NSURLRequest *)request delegate:(id)delegate directory:(NSString *)directory
{
    return [[[self alloc] _initWithRequest:request delegate:delegate directory:directory] autorelease];
}

+ (id)_downloadWithLoadingConnection:(NSURLConnection *)connection request:(NSURLRequest *)request
                            response:(NSURLResponse *)response delegate:(id)delegate proxy:(id)proxy
{
    return [[[self alloc] _initWithLoadingConnection:connection request:request response:response delegate:delegate
                                               proxy:proxy] autorelease];
}

// The directory is where the file goes, under the suggested name, when the delegate chooses no destination.
- (id)_initWithRequest:(NSURLRequest *)request delegate:(id)delegate directory:(NSString *)directory
{
    self = [self init];
    if (self != nil) {
        STATE->request = [request copy];
        STATE->directory = [directory copy];
        [STATE activateDownload:self delegate:delegate];
        [STATE beginSoon];
    }
    return self;
}

// A load that turned out to be a download: the load of the connection, whose response the caller has received, goes on
// as the download's. The caller's connection object is left without a load, so cancelling it does no harm. proxy is not
// used.
- (id)_initWithLoadingConnection:(NSURLConnection *)connection request:(NSURLRequest *)request
                        response:(NSURLResponse *)response delegate:(id)delegate proxy:(id)proxy
{
    self = [self init];
    if (self != nil) {
        STATE->request = [request copy];
        STATE->tookOver = YES;
        [STATE activateDownload:self delegate:delegate];
        [STATE performHere:@selector(beginWithResponse:) withObject:response];
        STATE->connection = [[connection _connectionTakingOverLoadWithDelegate:(id)STATE] retain];
    }
    return self;
}

@end
