// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: the NSURLConnection SPI that WebKit's resource loader uses. Same results on macOS 26.7.3 (x86_64):
// - -_initWithRequest:delegate:usesCache:maxContentLength:startImmediately:connectionProperties: with
//   startImmediately NO makes a connection that does not load until it is sent -start, then loads (response,
//   data, finish); with startImmediately YES it loads at once;
// - -_timingData is nil for a connection made without timing options;
// - after -setDefersCallbacks:YES the delegate gets no callbacks; after -setDefersCallbacks:NO it gets all of
//   them, in order.
// The server is a thread of this process on 127.0.0.1. No ARC.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <objc/message.h>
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
        const char *response = "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world";
        write(client, response, strlen(response));
        close(client);
    }
}

@interface Recorder : NSObject <NSURLConnectionDataDelegate> {
@public
    char order[16];
    int count;
    int failures;
}
@end

@implementation Recorder
- (void)note:(char)c
{
    if (count < (int) sizeof(order) - 1)
        order[count++] = c;
}
- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r
{
    [self note:'r'];
}
- (void)connection:(NSURLConnection *)c didReceiveData:(NSData *)d
{
    [self note:'d'];
}
- (void)connectionDidFinishLoading:(NSURLConnection *)c
{
    [self note:'f'];
}
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e
{
    failures++;
}
@end

static int failed;

static void report(const char *name, BOOL ok)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok)
        failed = 1;
}

static void spin(double seconds)
{
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static NSURLConnection *makeConnection(NSURLRequest *request, id delegate, BOOL startImmediately)
{
    SEL sel = sel_registerName("_initWithRequest:delegate:usesCache:maxContentLength:startImmediately:connectionProperties:");
    NSDictionary *properties = @{@"kCFURLConnectionSocketStreamProperties": @{}};
    return ((id (*)(id, SEL, id, id, BOOL, long long, BOOL, id)) objc_msgSend)([NSURLConnection alloc], sel, request,
                                                                                 delegate, YES, 0, startImmediately,
                                                                                 properties);
}

static BOOL loaded(Recorder *r)
{
    return r->failures == 0 && r->count >= 3 && r->order[0] == 'r' && r->order[r->count - 1] == 'f';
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
        NSString *string = [NSString stringWithFormat:@"http://127.0.0.1:%d/", ntohs(address.sin_port)];
        NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:string]];

        report("the SPI is there", [NSURLConnection instancesRespondToSelector:sel_registerName("_initWithRequest:delegate:usesCache:maxContentLength:startImmediately:connectionProperties:")] &&
                                       [NSURLConnection instancesRespondToSelector:sel_registerName("_timingData")] &&
                                       [NSURLConnection instancesRespondToSelector:sel_registerName("setDefersCallbacks:")]);
        if (failed)
            return 1;

        Recorder *later = [Recorder new];
        NSURLConnection *connection = makeConnection(request, later, NO);
        spin(0.5);
        report("a connection made with startImmediately NO waits for -start", later->count == 0);
        [connection start];
        spin(1);
        report("it loads once started", loaded(later));
        id timing = ((id (*)(id, SEL)) objc_msgSend)(connection, sel_registerName("_timingData"));
        report("_timingData is nil without timing options", timing == nil);

        Recorder *now = [Recorder new];
        NSURLConnection *immediate = makeConnection(request, now, YES);
        spin(1);
        report("a connection made with startImmediately YES loads at once", loaded(now));

        Recorder *deferred = [Recorder new];
        NSURLConnection *held = makeConnection(request, deferred, NO);
        [held start];
        ((void (*)(id, SEL, BOOL)) objc_msgSend)(held, sel_registerName("setDefersCallbacks:"), YES);
        spin(1);
        report("a deferring connection calls its delegate not at all", deferred->count == 0 && deferred->failures == 0);
        ((void (*)(id, SEL, BOOL)) objc_msgSend)(held, sel_registerName("setDefersCallbacks:"), NO);
        spin(1);
        report("once it stops deferring, every callback arrives in order", loaded(deferred));

        [connection release];
        [immediate release];
        [held release];
        [later release];
        [now release];
        [deferred release];
    }
    return failed;
}
