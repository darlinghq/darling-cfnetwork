// Copyright (C) 2026 Lubos Dolezel
//
// Guest test (quirk): how NSURLConnection hands data to a delegate that implements the private
// -connection:didReceiveData:lengthReceived:. Same results on macOS 10.14.4 (x86_64), for a file: URL:
// - a delegate with only that method gets all the data through it, with lengthReceived the length of each piece;
// - a delegate with it and -connection:didReceiveData: gets the data only through the private method;
// - a delegate with only -connection:didReceiveData: gets the data through that.
// The file is made in a temporary directory. No ARC.
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures;

#define CHECK(c) do { if (!(c)) { printf("FAIL: %s (line %d)\n", #c, __LINE__); failures++; } } while (0)

@interface Recorder : NSObject <NSURLConnectionDelegate>
{
@public
    BOOL done;
    BOOL failed;
    long long viaLength;     // bytes delivered through -connection:didReceiveData:lengthReceived:
    long long viaPlain;      // bytes delivered through -connection:didReceiveData:
    BOOL lengthMismatch;     // a lengthReceived that is not the length of its piece
}
@end

@implementation Recorder
- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    done = YES;
}
- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error
{
    failed = YES;
    done = YES;
}
@end

@interface LengthOnly : Recorder
@end

@implementation LengthOnly
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data lengthReceived:(long long)length
{
    viaLength += [data length];
    if (length != (long long)[data length])
        lengthMismatch = YES;
}
@end

@interface Both : LengthOnly
@end

@implementation Both
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    viaPlain += [data length];
}
@end

@interface PlainOnly : Recorder
@end

@implementation PlainOnly
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    viaPlain += [data length];
}
@end

static void load(Recorder *recorder, NSURL *url)
{
    NSURLRequest *request = [NSURLRequest requestWithURL:url];
    NSURLConnection *connection = [[NSURLConnection alloc] initWithRequest:request delegate:recorder
                                                          startImmediately:YES];
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:20];
    while (!recorder->done && [until timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    CHECK(recorder->done);
    CHECK(!recorder->failed);
    [connection release];
}

static void checkURL(NSURL *url, long long size)
{
    LengthOnly *lengthOnly = [[LengthOnly alloc] init];
    Both *both = [[Both alloc] init];
    PlainOnly *plainOnly = [[PlainOnly alloc] init];

    load(lengthOnly, url);
    CHECK(lengthOnly->viaLength == size);
    CHECK(!lengthOnly->lengthMismatch);

    load(both, url);
    CHECK(both->viaLength == size);
    CHECK(both->viaPlain == 0);
    CHECK(!both->lengthMismatch);

    load(plainOnly, url);
    CHECK(plainOnly->viaPlain == size);

    [lengthOnly release];
    [both release];
    [plainOnly release];
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    char dir[] = "/tmp/nsurl-length.XXXXXX";
    if (mkdtemp(dir) == NULL) {
        printf("FAIL: mkdtemp\n");
        return 1;
    }
    NSString *path = [[NSString stringWithUTF8String:dir] stringByAppendingPathComponent:@"big.txt"];
    NSMutableData *content = [NSMutableData dataWithLength:300000];
    memset([content mutableBytes], 'a', [content length]);
    [content writeToFile:path atomically:NO];

    checkURL([NSURL fileURLWithPath:path], 300000);

    unlink([path fileSystemRepresentation]);
    rmdir(dir);
    [pool release];
    printf(failures == 0 ? "PASS\n" : "FAIL: %d\n", failures);
    return failures != 0;
}
