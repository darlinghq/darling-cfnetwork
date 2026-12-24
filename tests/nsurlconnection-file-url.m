// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: NSURLConnection loads file: URLs, asynchronously and with +sendSynchronousRequest:. Same results on
// macOS 26.7.3 (x86_64):
// - the response is an NSURLResponse (not an NSHTTPURLResponse) for the file URL, with no text encoding name, the
//   file's size as expected length (-1 for an empty file) and the file name as suggested file name;
// - its MIME type is that of the file name extension (.html text/html, .css text/css, .png image/png even for content
//   that is no PNG), else what the content looks like: markup text/html, other text text/plain, binary data
//   application/octet-stream, nothing text/plain;
// - the data is the file's content;
// - a directory fails with NSURLErrorFileIsDirectory, a missing file with NSURLErrorFileDoesNotExist.
// Files are made in a temporary directory. No ARC.
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

@interface Recorder : NSObject <NSURLConnectionDataDelegate>
{
@public
    NSURLResponse *response;
    NSMutableData *data;
    NSError *error;
    BOOL done;
}
@end

@implementation Recorder
- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)aResponse
{
    [response release];
    response = [aResponse retain];
    [data release];
    data = [NSMutableData new];
}
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)someData
{
    [data appendData:someData];
}
- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    done = YES;
}
- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)anError
{
    error = [anError retain];
    done = YES;
}
- (void)dealloc
{
    [response release];
    [data release];
    [error release];
    [super dealloc];
}
@end

static int failed;

static void report(NSString *name, BOOL ok)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", [name UTF8String]);
    if (!ok)
        failed = 1;
}

static NSString *directory;

static NSURL *makeFile(NSString *name, NSData *content)
{
    NSString *path = [directory stringByAppendingPathComponent:name];
    [content writeToFile:path atomically:NO];
    return [NSURL fileURLWithPath:path];
}

static NSData *bytes(const char *text, size_t length)
{
    return [NSData dataWithBytes:text length:length];
}

static Recorder *load(NSURL *url)
{
    Recorder *recorder = [[Recorder new] autorelease];
    NSURLConnection *connection = [[NSURLConnection alloc] initWithRequest:[NSURLRequest requestWithURL:url]
                                                                  delegate:recorder];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!recorder->done && [end timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    [connection release];
    return recorder;
}

static void checkFile(NSString *name, NSData *content, NSString *mimeType)
{
    NSURL *url = makeFile(name, content);
    long long expectedLength = [content length] ? (long long)[content length] : -1;

    Recorder *recorder = load(url);
    NSURLResponse *response = recorder->response;
    report([NSString stringWithFormat:@"%@ loads", name], recorder->done && recorder->error == nil);
    report([NSString stringWithFormat:@"%@: a plain URL response for the file URL", name],
           response != nil && [response class] == [NSURLResponse class] && [[response URL] isEqual:url]);
    report([NSString stringWithFormat:@"%@: MIME type %@ (got %@)", name, mimeType, [response MIMEType]],
           [[response MIMEType] isEqualToString:mimeType]);
    report([NSString stringWithFormat:@"%@: expected length %lld (got %lld)", name, expectedLength,
                                      [response expectedContentLength]],
           [response expectedContentLength] == expectedLength);
    report([NSString stringWithFormat:@"%@: no text encoding name", name], [response textEncodingName] == nil);
    report([NSString stringWithFormat:@"%@: suggested file name", name], [[response suggestedFilename] isEqualToString:name]);
    report([NSString stringWithFormat:@"%@: the data is the content", name], [recorder->data isEqualToData:content]);

    NSURLResponse *syncResponse = nil;
    NSError *syncError = nil;
    NSData *syncData = [NSURLConnection sendSynchronousRequest:[NSURLRequest requestWithURL:url]
                                             returningResponse:&syncResponse error:&syncError];
    report([NSString stringWithFormat:@"%@: synchronous load", name],
           [syncData isEqualToData:content] && [[syncResponse MIMEType] isEqualToString:mimeType] && syncError == nil);
}

static void checkFailure(NSString *name, NSURL *url, NSInteger code)
{
    Recorder *recorder = load(url);
    report([NSString stringWithFormat:@"%@ fails with %ld (got %@ %ld)", name, (long)code, [recorder->error domain],
                                      (long)[recorder->error code]],
           recorder->response == nil && [[recorder->error domain] isEqualToString:NSURLErrorDomain] &&
               [recorder->error code] == code);
    NSURLResponse *syncResponse = nil;
    NSError *syncError = nil;
    NSData *syncData = [NSURLConnection sendSynchronousRequest:[NSURLRequest requestWithURL:url]
                                             returningResponse:&syncResponse error:&syncError];
    report([NSString stringWithFormat:@"%@: synchronous load fails too", name],
           syncData == nil && syncResponse == nil && [syncError code] == code);
}

int main(void)
{
    @autoreleasepool {
        char pattern[] = "/tmp/nsurlconnection-file-url.XXXXXX";
        if (mkdtemp(pattern) == NULL) {
            perror("mkdtemp");
            return 1;
        }
        directory = [NSString stringWithUTF8String:pattern];

        checkFile(@"page.html", bytes("<p>hi</p>", 9), @"text/html");
        checkFile(@"style.css", bytes("body{}", 6), @"text/css");
        checkFile(@"image.png", bytes("xyz", 3), @"image/png");
        checkFile(@"upper.HTML", bytes("xyz", 3), @"text/html");
        checkFile(@"notes.unknownext", bytes("xyz", 3), @"text/plain");
        checkFile(@"markup", bytes("  \n<HTML>x", 10), @"text/html");
        checkFile(@"binary", bytes("\0\1\2\3\377\376\0\0", 8), @"application/octet-stream");
        checkFile(@"escape", bytes("a\033[0m", 5), @"text/plain");
        checkFile(@"empty.txt", [NSData data], @"text/plain");
        // more than one read's worth
        NSMutableData *large = [NSMutableData dataWithLength:200000];
        memset([large mutableBytes], 'x', [large length]);
        checkFile(@"large.txt", large, @"text/plain");

        NSString *sub = [directory stringByAppendingPathComponent:@"sub"];
        [[NSFileManager defaultManager] createDirectoryAtPath:sub withIntermediateDirectories:NO attributes:nil error:NULL];
        checkFailure(@"a directory", [NSURL fileURLWithPath:sub], NSURLErrorFileIsDirectory);
        checkFailure(@"a missing file", [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:@"missing.html"]],
                     NSURLErrorFileDoesNotExist);

        [[NSFileManager defaultManager] removeItemAtPath:directory error:NULL];
    }
    return failed;
}
