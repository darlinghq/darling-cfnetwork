// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: NSURLDownload. Same results on macOS 26.7.3 (x86_64), except for the checks marked "documented", which
// that version cannot show: it holds the whole body back and makes the file only at the end of the load.
//
// usage: nsurldownload <empty directory>
//
// The server is a thread of this process on 127.0.0.1. No ARC, no blocks: builds for the ppc slices too.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <zlib.h>

static int port;
static int failures;
static NSString *directory;

#define CHECK(condition, name) checkThat((condition) ? 1 : 0, name)
static void checkThat(int ok, const char *name)
{
    printf("%s: %s\n", ok ? "ok" : "FAIL", name);
    if (!ok)
        failures++;
}

#define RESPONSE(status, headers) "HTTP/1.1 " status "\r\nConnection: close\r\n" headers "\r\n"
#define VERSIONED "ETag: \"abc\"\r\nLast-Modified: Tue, 01 Dec 2020 00:00:00 GMT\r\nAccept-Ranges: bytes\r\n"
#define BINARY "Content-Type: application/octet-stream\r\n"

static void put(int client, const char *text)
{
    write(client, text, strlen(text));
}

static void *serve(void *argument)
{
    int client = (int)(long)argument;
    char request[8192], path[512] = "";
    int length = 0, got;
    while (length < 8000 && (got = read(client, request + length, 8000 - length)) > 0) {
        length += got;
        request[length] = 0;
        if (strstr(request, "\r\n\r\n"))
            break;
    }
    request[length] = 0;
    sscanf(request, "%*s %511s", path);

    if (!strcmp(path, "/plain.bin"))
        put(client, RESPONSE("200 OK", BINARY "Content-Length: 10\r\n") "0123456789");
    else if (!strcmp(path, "/named"))
        put(client, RESPONSE("200 OK", BINARY "Content-Length: 5\r\nContent-Disposition: attachment; filename=\"named.dat\"\r\n") "named");
    else if (!strcmp(path, "/redirect"))
        put(client, RESPONSE("302 Found", "Location: /cookie\r\nSet-Cookie: download=yes\r\nContent-Length: 0\r\n"));
    else if (!strcmp(path, "/cookie"))
        put(client, strstr(request, "download=yes") ? RESPONSE("200 OK", BINARY "Content-Length: 3\r\n") "yes"
                                                    : RESPONSE("200 OK", BINARY "Content-Length: 2\r\n") "no");
    else if (!strcmp(path, "/missing"))
        put(client, RESPONSE("404 Not Found", "Content-Type: text/html\r\nContent-Length: 4\r\n") "nope");
    else if (!strcmp(path, "/forbidden"))
        put(client, RESPONSE("403 Forbidden", "Content-Type: text/html\r\nContent-Length: 4\r\n") "nope");
    else if (!strcmp(path, "/empty.txt"))
        put(client, RESPONSE("200 OK", "Content-Type: text/plain\r\nContent-Length: 0\r\n"));
    else if (!strcmp(path, "/resumable.bin")) {
        if (strstr(request, "Range: bytes=10-") && strstr(request, "If-Range: \"abc\""))
            put(client, RESPONSE("206 Partial Content", VERSIONED BINARY "Content-Range: bytes 10-19/20\r\nContent-Length: 10\r\n") "abcdefghij");
        else {
            put(client, RESPONSE("200 OK", VERSIONED BINARY "Content-Length: 20\r\n") "0123456789");
            sleep(3);
        }
    } else if (!strcmp(path, "/changed.bin")) {
        put(client, RESPONSE("200 OK", VERSIONED BINARY "Content-Length: 5\r\n") "whole");
    } else if (!strcmp(path, "/file.txt.gz")) {
        unsigned char packed[256];
        char headers[256];
        z_stream stream;
        memset(&stream, 0, sizeof(stream));
        deflateInit2(&stream, 9, Z_DEFLATED, 31, 8, 0);
        stream.next_in = (Bytef *)"hello hello hello";
        stream.avail_in = 17;
        stream.next_out = packed;
        stream.avail_out = sizeof(packed);
        deflate(&stream, Z_FINISH);
        snprintf(headers, sizeof(headers), RESPONSE("200 OK", "Content-Type: application/x-gzip\r\nContent-Length: %d\r\n"), (int)stream.total_out);
        put(client, headers);
        write(client, packed, stream.total_out);
        deflateEnd(&stream);
    } else
        put(client, RESPONSE("200 OK", "Content-Type: text/html\r\nContent-Length: 2\r\n") "ok");
    shutdown(client, SHUT_WR);
    while (read(client, request, sizeof(request)) > 0)
        ;
    close(client);
    return NULL;
}

static void *listenLoop(void *argument)
{
    for (;;) {
        pthread_t thread;
        int client = accept((int)(long)argument, NULL, NULL);
        if (client < 0)
            return NULL;
        pthread_create(&thread, NULL, serve, (void *)(long)client);
        pthread_detach(thread);
    }
}

@interface Recorder : NSObject {
@public
    NSMutableString *events;
    NSString *destination, *created, *suggested;
    BOOL overwrite, decode, cancelsAtData, done;
    long long received, resumedFrom;
    NSError *error;
}
@end

@implementation Recorder
- (id)init
{
    self = [super init];
    events = [[NSMutableString alloc] init];
    resumedFrom = -1;
    return self;
}
- (void)dealloc
{
    [events release];
    [destination release];
    [created release];
    [suggested release];
    [error release];
    [super dealloc];
}
- (void)downloadDidBegin:(NSURLDownload *)download
{
    [events appendString:@"begin "];
}
- (NSURLRequest *)download:(NSURLDownload *)download willSendRequest:(NSURLRequest *)request redirectResponse:(NSURLResponse *)response
{
    [events appendString:(response != nil ? @"redirect " : @"send ")];
    return request;
}
- (void)download:(NSURLDownload *)download didReceiveResponse:(NSURLResponse *)response
{
    [events appendString:@"response "];
}
- (void)download:(NSURLDownload *)download willResumeWithResponse:(NSURLResponse *)response fromByte:(long long)start
{
    [events appendString:@"resume "];
    resumedFrom = start;
}
- (BOOL)download:(NSURLDownload *)download shouldDecodeSourceDataOfMIMEType:(NSString *)type
{
    [events appendString:@"decode? "];
    return decode;
}
- (void)download:(NSURLDownload *)download decideDestinationWithSuggestedFilename:(NSString *)name
{
    [events appendString:@"decide "];
    suggested = [name copy];
    if (destination != nil)
        [download setDestination:destination allowOverwrite:overwrite];
}
- (void)download:(NSURLDownload *)download didCreateDestination:(NSString *)path
{
    [events appendString:@"create "];
    created = [path copy];
}
- (void)download:(NSURLDownload *)download didReceiveDataOfLength:(NSUInteger)length
{
    received += length;
    if (cancelsAtData && length > 0) {
        [download cancel];
        done = YES;
    }
}
- (void)downloadDidFinish:(NSURLDownload *)download
{
    [events appendString:@"finish"];
    done = YES;
}
- (void)download:(NSURLDownload *)download didFailWithError:(NSError *)anError
{
    [events appendString:@"fail"];
    error = [anError retain];
    done = YES;
}
@end

@interface NSURLDownload (SPI)
+ (id)_downloadWithLoadingConnection:(NSURLConnection *)connection request:(NSURLRequest *)request
                            response:(NSURLResponse *)response delegate:(id)delegate proxy:(id)proxy;
@end

// Turns its connection into a download when the response comes, as WebKit does.
@interface Converter : NSObject {
@public
    Recorder *recorder;
    BOOL heardMore;
}
@end

@implementation Converter
- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response
{
    [NSURLDownload _downloadWithLoadingConnection:connection request:[connection originalRequest] response:response
                                         delegate:recorder proxy:nil];
    [connection cancel];
}
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data { heardMore = YES; }
- (void)connectionDidFinishLoading:(NSURLConnection *)connection { heardMore = YES; }
- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error { heardMore = YES; }
@end

@interface LateRecorder : Recorder {
@public
    double delay;
}
@end

@implementation LateRecorder
- (void)setDestinationOf:(NSURLDownload *)download
{
    [download setDestination:destination allowOverwrite:NO];
}
- (void)download:(NSURLDownload *)download decideDestinationWithSuggestedFilename:(NSString *)name
{
    [events appendString:@"decide "];
    [self performSelector:@selector(setDestinationOf:) withObject:download afterDelay:delay];
}
@end

static NSString *inDirectory(NSString *name)
{
    return [directory stringByAppendingPathComponent:name];
}

static NSURLRequest *requestFor(NSString *path)
{
    return [NSURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d%@", port, path]]];
}

static Recorder *recorder(NSString *name)
{
    Recorder *result = [[[Recorder alloc] init] autorelease];
    result->destination = [(name != nil ? inDirectory(name) : nil) copy];
    return result;
}

static void waitFor(Recorder *delegate, double seconds)
{
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!delegate->done && [limit timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

static NSURLDownload *load(NSString *path, Recorder *delegate)
{
    NSURLDownload *download = [[[NSURLDownload alloc] initWithRequest:requestFor(path) delegate:delegate] autorelease];
    waitFor(delegate, 10);
    return download;
}

static BOOL fileIs(NSString *path, const char *text)
{
    NSData *data = [NSData dataWithContentsOfFile:path];
    return data != nil && [data length] == strlen(text) && memcmp([data bytes], text, strlen(text)) == 0;
}

static BOOL exists(NSString *path)
{
    return [[NSFileManager defaultManager] fileExistsAtPath:path];
}

int main(int argc, char **argv)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    pthread_t thread;
    Recorder *r;
    NSURLDownload *download;
    NSData *resumeData;
    Converter *converter;
    int listener = socket(AF_INET, SOCK_STREAM, 0);

    if (argc != 2)
        return 2;
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    directory = [[NSString alloc] initWithUTF8String:argv[1]];
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    bind(listener, (struct sockaddr *)&address, sizeof(address));
    listen(listener, 16);
    getsockname(listener, (struct sockaddr *)&address, &length);
    port = ntohs(address.sin_port);
    pthread_create(&thread, NULL, listenLoop, (void *)(long)listener);

    r = recorder(@"a.bin");
    download = [[[NSURLDownload alloc] initWithRequest:requestFor(@"/plain.bin") delegate:r] autorelease];
    CHECK([r->events length] == 0, "the delegate hears nothing before the initializer returns");
    CHECK([download deletesFileUponFailure], "deletesFileUponFailure is YES at first");
    waitFor(r, 10);
    CHECK([r->events isEqualToString:@"begin send response decide create finish"], "quirk: order of the messages");
    CHECK(r->received == 10 && fileIs(inDirectory(@"a.bin"), "0123456789"), "the file has the body");
    CHECK([r->created isEqualToString:inDirectory(@"a.bin")] && [r->suggested isEqualToString:@"plain.bin"], "names: created and suggested");
    CHECK([download resumeData] == nil, "no resume data after success");

    r = recorder(@"a.bin");
    load(@"/named", r);
    // QUIRK: the names given in place of an existing file (macOS 26.7.3).
    CHECK([r->created isEqualToString:inDirectory(@"a-1.bin")] && fileIs(r->created, "named"), "quirk: an existing file is kept: a-1.bin");
    CHECK([r->suggested isEqualToString:@"named.dat"], "suggested name from Content-Disposition");
    r = recorder(@"a.bin");
    load(@"/named", r);
    CHECK([r->created isEqualToString:inDirectory(@"a-2.bin")], "quirk: then a-2.bin");
    r = recorder(@"a.bin");
    r->overwrite = YES;
    load(@"/named", r);
    CHECK([r->created isEqualToString:inDirectory(@"a.bin")] && fileIs(r->created, "named"), "allowOverwrite replaces the file");

    r = recorder(@"r.bin");
    download = load(@"/redirect", r);
    CHECK([r->events isEqualToString:@"begin send redirect response decide create finish"], "redirect: order of the messages");
    CHECK(fileIs(inDirectory(@"r.bin"), "yes"), "redirect: a cookie it sets is sent with the next request");
    CHECK([[[[download request] URL] path] isEqualToString:@"/redirect"], "-request is the first request");

    r = recorder(@"m.bin");
    load(@"/missing", r);
    CHECK([r->events isEqualToString:@"begin send fail"] && [r->error code] == NSURLErrorFileDoesNotExist, "quirk: 404 fails without a response");
    CHECK([[r->error domain] isEqualToString:NSURLErrorDomain] && !exists(inDirectory(@"m.bin")), "404: domain, no file");
    r = recorder(@"m.bin");
    load(@"/forbidden", r);
    CHECK([r->error code] == NSURLErrorNoPermissionsToReadFile, "quirk: 403 is NSURLErrorNoPermissionsToReadFile");

    r = recorder(@"e.txt");
    load(@"/empty.txt", r);
    CHECK([r->events isEqualToString:@"begin send response decide create finish"] && fileIs(inDirectory(@"e.txt"), ""), "an empty body makes an empty file");

    r = recorder(@"nodir/x.bin");
    load(@"/plain.bin", r);
    CHECK([r->events isEqualToString:@"begin send response decide fail"] && [r->error code] == NSURLErrorCannotOpenFile, "a directory that does not exist");

    r = recorder(nil);
    load(@"/plain.bin", r);
    // QUIRK: without a destination the file goes to the temporary directory (macOS 26.7.3).
    CHECK(r->created != nil && fileIs(r->created, "0123456789")
        && [[[r->created stringByDeletingLastPathComponent] stringByStandardizingPath] isEqualToString:[NSTemporaryDirectory() stringByStandardizingPath]],
        "quirk: no destination: a file in the temporary directory");
    if (r->created != nil)
        [[NSFileManager defaultManager] removeItemAtPath:r->created error:NULL];

    r = recorder(@"second.bin");
    download = [[[NSURLDownload alloc] initWithRequest:requestFor(@"/plain.bin") delegate:r] autorelease];
    [download setDestination:inDirectory(@"first.bin") allowOverwrite:NO];
    waitFor(r, 10);
    CHECK([r->events isEqualToString:@"begin send response create finish"] && exists(inDirectory(@"first.bin")) && !exists(inDirectory(@"second.bin")),
        "a destination set in advance: the delegate is not asked");

    r = recorder(@"g1");
    r->decode = YES;
    load(@"/file.txt.gz", r);
    CHECK([r->events isEqualToString:@"begin send response decode? decide create finish"], "gzip: the delegate is asked");
    CHECK(fileIs(inDirectory(@"g1"), "hello hello hello") && [r->suggested isEqualToString:@"file.txt"], "gzip: decoded, suggested name without .gz");
    r = recorder(@"g2");
    load(@"/file.txt.gz", r);
    CHECK([[NSData dataWithContentsOfFile:inDirectory(@"g2")] length] == (NSUInteger)r->received && [r->suggested isEqualToString:@"file.txt.gz"],
        "gzip: kept as it is after NO");

    r = recorder(nil);
    download = [[[NSURLDownload alloc] initWithRequest:requestFor(@"/plain.bin") delegate:r] autorelease];
    [download cancel];
    [download cancel];
    waitFor(r, 0.5);
    CHECK([r->events length] == 0, "cancelled at once: no messages");

    r = recorder(@"copy.bin");
    [[[NSURLDownload alloc] initWithRequest:[NSURLRequest requestWithURL:[NSURL fileURLWithPath:inDirectory(@"first.bin")]] delegate:r] autorelease];
    waitFor(r, 10);
    CHECK(fileIs(inDirectory(@"copy.bin"), "0123456789"), "a file URL");

    r = recorder(nil);
    [[[NSURLDownload alloc] initWithRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"http://127.0.0.1:1/"]] delegate:r] autorelease];
    waitFor(r, 10);
    CHECK([r->events isEqualToString:@"begin send fail"] && [r->error code] == NSURLErrorCannotConnectToHost, "refused connection");

    CHECK(![NSURLDownload canResumeDownloadDecodedWithEncodingMIMEType:@"application/x-gzip"]
        && [NSURLDownload canResumeDownloadDecodedWithEncodingMIMEType:@"application/macbinary"], "canResumeDownloadDecodedWithEncodingMIMEType:");

    if (getenv("NSURLDOWNLOAD_SKIP_DOCUMENTED") == NULL) {
        r = recorder(@"c1.bin");
        r->cancelsAtData = YES;
        download = load(@"/resumable.bin", r);
        CHECK(r->created != nil && !exists(inDirectory(@"c1.bin")) && [download resumeData] == nil, "documented: cancel deletes the file");

        r = recorder(@"c2.bin");
        r->cancelsAtData = YES;
        download = [[[NSURLDownload alloc] initWithRequest:requestFor(@"/resumable.bin") delegate:r] autorelease];
        [download setDeletesFileUponFailure:NO];
        waitFor(r, 10);
        resumeData = [download resumeData];
        CHECK(fileIs(inDirectory(@"c2.bin"), "0123456789") && resumeData != nil, "documented: the file is kept, with resume data");
        r = recorder(nil);
        [[[NSURLDownload alloc] initWithResumeData:resumeData delegate:r path:inDirectory(@"c2.bin")] autorelease];
        waitFor(r, 10);
        CHECK(r->resumedFrom == 10 && [r->events isEqualToString:@"begin send resume finish"], "documented: resumes from byte 10");
        CHECK(fileIs(inDirectory(@"c2.bin"), "0123456789abcdefghij"), "documented: the file is complete");

        // what WebKit relies on: a destination set in a later turn of the run loop, and a load taken over
        r = [[[LateRecorder alloc] init] autorelease];
        r->destination = [inDirectory(@"late.bin") copy];
        load(@"/plain.bin", r);
        CHECK(fileIs(inDirectory(@"late.bin"), "0123456789") && [r->created isEqualToString:inDirectory(@"late.bin")],
            "a destination set soon after the delegate was asked");
        r = [[[LateRecorder alloc] init] autorelease];
        r->destination = [inDirectory(@"later.bin") copy];
        ((LateRecorder *)r)->delay = 1;
        load(@"/resumable.bin", r);    // this body takes longer
        CHECK([r->created isEqualToString:inDirectory(@"later.bin")], "a destination set while the body comes in");

        converter = [[[Converter alloc] init] autorelease];
        r = converter->recorder = recorder(@"t.bin");
        [NSURLConnection connectionWithRequest:requestFor(@"/plain.bin") delegate:(id)converter];
        waitFor(r, 10);
        CHECK([r->events isEqualToString:@"begin response decide create finish"] && fileIs(inDirectory(@"t.bin"), "0123456789"),
            "SPI: a connection turned into a download");
        CHECK(!converter->heardMore, "SPI: its first delegate hears nothing more");

        // the connection ends before Content-Length bytes have come
        r = recorder(@"s.bin");
        load(@"/resumable.bin", r);
        CHECK([r->error code] == NSURLErrorNetworkConnectionLost && !exists(inDirectory(@"s.bin")), "a body cut short fails; the file is deleted");
    }

    printf("%s, %d failures\n", failures == 0 ? "PASS" : "FAIL", failures);
    [pool release];
    return failures != 0;
}
