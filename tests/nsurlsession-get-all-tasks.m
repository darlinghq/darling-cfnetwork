// Copyright (C) 2026 Lubos Dolezel
// Guest test: -[NSURLSession getAllTasksWithCompletionHandler:] hands the session's running tasks to its
// handler on the delegate queue, and a task that was cancelled is not in the list. The task connects to a
// listener of this process that never answers. No ARC.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures;
static void report_check(const char *name, BOOL ok)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok)
        failures++;
}

int main(void)
{
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(listener, 8) != 0) {
        puts("FAIL: listen");
        return 1;
    }
    socklen_t length = sizeof(address);
    getsockname(listener, (struct sockaddr *)&address, &length);

    @autoreleasepool {
        NSURLSession *session = nil;
        NSOperationQueue *queue = [[[NSOperationQueue alloc] init] autorelease];
        session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
            delegate:nil delegateQueue:queue];
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/", ntohs(address.sin_port)]];
        NSURLSessionDataTask *running = [session dataTaskWithURL:url];
        [running resume];
        [NSThread sleepForTimeInterval:0.5];

        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSArray *seen = nil;
        __block BOOL onDelegateQueue = NO;
        [session getAllTasksWithCompletionHandler:^(NSArray *tasks) {
            seen = [tasks retain];
            onDelegateQueue = [NSOperationQueue currentQueue] == queue;
            dispatch_semaphore_signal(done);
        }];
        report_check("the handler is called", dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
        report_check("the running task is listed", [seen containsObject:running]);
        report_check("the handler runs on the delegate queue", onDelegateQueue);
        [seen release];

        [running cancel];
        [NSThread sleepForTimeInterval:0.5];
        __block NSUInteger remaining = 99;
        [session getAllTasksWithCompletionHandler:^(NSArray *tasks) {
            remaining = [tasks count];
            dispatch_semaphore_signal(done);
        }];
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        report_check("a cancelled task is not listed", remaining == 0);
        [session invalidateAndCancel];
    }
    close(listener);
    puts(failures ? "FAILED" : "ALL PASSED");
    return failures ? 1 : 0;
}
