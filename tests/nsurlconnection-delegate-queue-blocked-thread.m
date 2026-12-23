// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: an NSURLConnection given a delegate queue with -setDelegateQueue: loads and calls its delegate on
// that queue while the thread that started it does not run its run loop at all (here it waits on a semaphore
// the delegate signals), and while that thread runs its run loop in a mode of its own only. Same results on
// macOS 26.7.3 (x86_64). The server is a thread of this process on 127.0.0.1. No ARC.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int listener;

static void *serve(void *unused)
{
    for (;;) {
        int client = accept(listener, NULL, NULL);
        if (client < 0)
            return NULL;
        char request[2048];
        read(client, request, sizeof(request));
        const char *response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
        write(client, response, strlen(response));
        close(client);
    }
}

@interface Waiter : NSObject <NSURLConnectionDataDelegate> {
@public
    dispatch_semaphore_t done;
    volatile int responses, finished, failed;
    volatile BOOL onMainThread;
}
@end

@implementation Waiter
- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r
{
    responses++;
    if ([NSThread isMainThread])
        onMainThread = YES;
}
- (void)connectionDidFinishLoading:(NSURLConnection *)c
{
    finished++;
    dispatch_semaphore_signal(done);
}
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e
{
    failed++;
    dispatch_semaphore_signal(done);
}
@end

static int failures;

static void report(const char *name, BOOL ok)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok)
        failures++;
}

int main(void)
{
    listener = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(listener, 8) != 0) {
        puts("FAIL: listen");
        return 1;
    }
    socklen_t length = sizeof(address);
    getsockname(listener, (struct sockaddr *)&address, &length);
    pthread_t thread;
    pthread_create(&thread, NULL, serve, NULL);

    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/", ntohs(address.sin_port)]];
        NSOperationQueue *queue = [[NSOperationQueue alloc] init];

        // 1. the starting thread blocks until the delegate is done
        Waiter *blocked = [Waiter new];
        blocked->done = dispatch_semaphore_create(0);
        NSURLConnection *first = [[NSURLConnection alloc] initWithRequest:[NSURLRequest requestWithURL:url]
                                                                 delegate:blocked
                                                         startImmediately:NO];
        [first setDelegateQueue:queue];
        [first start];
        long timedOut = dispatch_semaphore_wait(blocked->done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
        report("it loads while the starting thread is blocked", !timedOut && blocked->finished == 1 && blocked->responses == 1 && blocked->failed == 0);
        report("the delegate is called off the starting thread", !blocked->onMainThread);

        // 2. the starting thread runs its run loop in a mode of its own only
        Waiter *ownMode = [Waiter new];
        ownMode->done = dispatch_semaphore_create(0);
        NSURLConnection *second = [[NSURLConnection alloc] initWithRequest:[NSURLRequest requestWithURL:url]
                                                                  delegate:ownMode
                                                          startImmediately:NO];
        [second setDelegateQueue:queue];
        [second start];
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:10];
        while (ownMode->finished + ownMode->failed == 0 && [end timeIntervalSinceNow] > 0)
            [[NSRunLoop currentRunLoop] runMode:@"TestPrivateMode" beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        report("it loads while the starting thread runs another mode", ownMode->finished == 1 && ownMode->failed == 0);

        [first release];
        [second release];
        [blocked release];
        [ownMode release];
        [queue release];
    }
    return failures;
}
