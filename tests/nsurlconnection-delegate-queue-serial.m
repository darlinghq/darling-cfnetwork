// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: an NSURLConnection whose delegate queue runs several operations at once (an NSOperationQueue with the
// default maximum, as WebKit's resource loader uses) still calls its delegate one message at a time and in order:
// the response, then each piece of data, then the completion, each call starting after the previous one returned,
// even when the delegate takes long over a call. Same results on macOS 10.14.4 (x86_64). The file of the load is
// big enough to come in several pieces; it is made in a temporary directory. No ARC.
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures;

#define CHECK(c) do { if (!(c)) { printf("FAIL: %s (line %d)\n", #c, __LINE__); failures++; } } while (0)

@interface SlowDelegate : NSObject <NSURLConnectionDataDelegate>
{
@public
    NSLock *lock;
    int inside;          // delegate calls running now
    BOOL overlapped;     // a call started while another was running
    char order[64];
    int count;
    long long received;
    volatile BOOL done;
}
@end

@implementation SlowDelegate
- (id)init
{
    if ((self = [super init]))
        lock = [[NSLock alloc] init];
    return self;
}
- (void)dealloc
{
    [lock release];
    [super dealloc];
}
- (void)enter:(char)c
{
    [lock lock];
    if (inside++ > 0)
        overlapped = YES;
    if (count < (int)sizeof(order) - 1 && (count == 0 || order[count - 1] != c))
        order[count++] = c;
    [lock unlock];
}
- (void)leave
{
    [lock lock];
    inside--;
    [lock unlock];
}
- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response
{
    [self enter:'r'];
    usleep(300000);
    [self leave];
}
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    [self enter:'d'];
    received += [data length];
    [self leave];
}
- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    [self enter:'f'];
    [self leave];
    done = YES;
}
- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error
{
    [self enter:'e'];
    [self leave];
    done = YES;
}
@end

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    char dir[] = "/tmp/nsurl-serial.XXXXXX";
    if (mkdtemp(dir) == NULL) {
        printf("FAIL: mkdtemp\n");
        return 1;
    }
    NSString *path = [[NSString stringWithUTF8String:dir] stringByAppendingPathComponent:@"big.txt"];
    NSMutableData *content = [NSMutableData dataWithLength:1000000];
    memset([content mutableBytes], 'a', [content length]);
    [content writeToFile:path atomically:NO];

    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    [queue setMaxConcurrentOperationCount:NSOperationQueueDefaultMaxConcurrentOperationCount];
    SlowDelegate *delegate = [[SlowDelegate alloc] init];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL fileURLWithPath:path]];
    NSURLConnection *connection = [[NSURLConnection alloc] initWithRequest:request delegate:delegate
                                                          startImmediately:NO];
    [connection setDelegateQueue:queue];
    [connection start];
    int i;
    for (i = 0; i < 300 && !delegate->done; i++)
        usleep(50000);

    CHECK(delegate->done);
    CHECK(!delegate->overlapped);
    CHECK(strcmp(delegate->order, "rdf") == 0);
    CHECK(delegate->received == 1000000);
    printf("order %s\n", delegate->order);

    [queue waitUntilAllOperationsAreFinished];
    [connection release];
    [delegate release];
    [queue release];
    unlink([path fileSystemRepresentation]);
    rmdir(dir);
    [pool release];
    printf(failures == 0 ? "PASS\n" : "FAIL: %d\n", failures);
    return failures != 0;
}
