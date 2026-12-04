// Copyright (C) 2026 Lubos Dolezel
// Guest test: events of an NSURLConnection that arrive while it is unscheduled from every run loop are
// kept and delivered once it is scheduled again, and nothing touches the run loop source that was removed.
// The server is a thread of this process on 127.0.0.1. No ARC.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures;
static void report_check(const char *name, BOOL ok)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok)
        failures++;
}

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

@interface Collector : NSObject {
@public
    int responses, finished, failed;
    NSMutableData *body;
}
@end
@implementation Collector
- (id)init { if ((self = [super init])) body = [[NSMutableData alloc] init]; return self; }
- (void)dealloc { [body release]; [super dealloc]; }
- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r { responses++; }
- (void)connection:(NSURLConnection *)c didReceiveData:(NSData *)d { [body appendData:d]; }
- (void)connectionDidFinishLoading:(NSURLConnection *)c { finished++; }
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e { failed++; }
@end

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
        NSRunLoop *loop = [NSRunLoop currentRunLoop];

        // 1. unscheduled before the response arrives, scheduled again afterwards
        for (int round = 0; round < 20; round++) {
            Collector *collector = [[[Collector alloc] init] autorelease];
            NSURLConnection *connection = [[NSURLConnection alloc] initWithRequest:[NSURLRequest requestWithURL:url]
                delegate:collector startImmediately:NO];
            [connection scheduleInRunLoop:loop forMode:NSDefaultRunLoopMode];
            [connection start];
            [connection unscheduleFromRunLoop:loop forMode:NSDefaultRunLoopMode];
            [NSThread sleepForTimeInterval:0.15];
            [connection scheduleInRunLoop:loop forMode:NSDefaultRunLoopMode];
            NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:5];
            while (collector->finished == 0 && collector->failed == 0 && [limit timeIntervalSinceNow] > 0)
                [loop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            if (round == 0) {
                report_check("events queued while unscheduled are delivered after scheduling again",
                      collector->responses == 1 && collector->finished == 1 && [collector->body length] == 5);
            } else if (collector->finished != 1 || collector->failed != 0) {
                report_check("every round delivers", NO);
            }
            [connection release];
        }

        // 2. cancelled while unscheduled, and released with a response pending
        for (int round = 0; round < 20; round++) {
            Collector *collector = [[[Collector alloc] init] autorelease];
            NSURLConnection *connection = [[NSURLConnection alloc] initWithRequest:[NSURLRequest requestWithURL:url]
                delegate:collector startImmediately:NO];
            [connection scheduleInRunLoop:loop forMode:NSDefaultRunLoopMode];
            [connection start];
            [connection unscheduleFromRunLoop:loop forMode:NSDefaultRunLoopMode];
            [NSThread sleepForTimeInterval:0.05];
            [connection cancel];
            [connection release];
        }
        [NSThread sleepForTimeInterval:0.3];
        report_check("cancelling while unscheduled does not crash", YES);
    }
    puts(failures ? "FAILED" : "ALL PASSED");
    return failures ? 1 : 0;
}
