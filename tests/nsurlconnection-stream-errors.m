// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: the errors an NSURLConnection fails with when its connection cannot be made or is lost. The expectations
// were checked on macOS 26.7.3 (x86_64).
// The server is a thread of this process on 127.0.0.1. No ARC, no blocks.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int port;
static int failures;

static void *listenLoop(void *argument)
{
    for (;;) {
        char request[4096], path[64] = "";
        int length = 0, got;
        const char *answer = "";
        int client = accept((int)(long)argument, NULL, NULL);
        if (client < 0)
            return NULL;
        while (length < 4000 && (got = read(client, request + length, 4000 - length)) > 0) {
            length += got;
            request[length] = 0;
            if (strstr(request, "\r\n\r\n"))
                break;
        }
        request[length] = 0;
        sscanf(request, "%*s %63s", path);
        if (!strcmp(path, "/short"))
            answer = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 100\r\n\r\n0123456789";
        else if (!strcmp(path, "/no-body"))
            answer = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 100\r\n\r\n";
        else if (!strcmp(path, "/exact"))
            answer = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 10\r\n\r\n0123456789";
        else if (!strcmp(path, "/until-close"))
            answer = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n0123456789";
        else if (!strcmp(path, "/head"))
            answer = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 100\r\n\r\n";
        else if (!strcmp(path, "/not-modified"))
            answer = "HTTP/1.1 304 Not Modified\r\nConnection: close\r\nContent-Length: 100\r\n\r\n";
        // "/nothing": closed without a response
        write(client, answer, strlen(answer));
        shutdown(client, SHUT_WR);
        while (read(client, request, sizeof(request)) > 0)
            ;
        close(client);
    }
}

@interface Recorder : NSObject {
@public
    BOOL finished;
    BOOL responded;
    int received;
    NSError *error;
}
@end

@implementation Recorder
- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r { responded = YES; }
- (void)connection:(NSURLConnection *)c didReceiveData:(NSData *)d { received += (int)[d length]; }
- (void)connectionDidFinishLoading:(NSURLConnection *)c { finished = YES; }
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e { error = [e retain]; }
@end

// code: of NSURLErrorDomain, 0 for a load that finishes
static void load(NSString *address, NSString *method, NSInteger code, const char *name)
{
    Recorder *r = [[[Recorder alloc] init] autorelease];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:address]];
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:15];
    BOOL ok;
    [request setHTTPMethod:method];
    [NSURLConnection connectionWithRequest:request delegate:(id)r];
    while (!r->finished && r->error == nil && [limit timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    ok = code == 0 ? r->finished
        : [[r->error domain] isEqualToString:NSURLErrorDomain] && [r->error code] == code
            && [[[r->error userInfo] objectForKey:NSURLErrorFailingURLStringErrorKey] isEqualToString:address];
    printf("%s: %s (finished %d, response %d, %d bytes, %s %d, %s)\n", ok ? "ok" : "FAIL", name, r->finished, r->responded, r->received,
        [[r->error domain] UTF8String], (int)[r->error code], [[[[r->error userInfo] allKeys] description] UTF8String]);
    if (!ok)
        failures++;
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    pthread_t thread;
    NSString *base;
    int listener = socket(AF_INET, SOCK_STREAM, 0);

    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    bind(listener, (struct sockaddr *)&address, sizeof(address));
    listen(listener, 16);
    getsockname(listener, (struct sockaddr *)&address, &length);
    port = ntohs(address.sin_port);
    pthread_create(&thread, NULL, listenLoop, (void *)(long)listener);
    base = [NSString stringWithFormat:@"http://127.0.0.1:%d", port];

    load(@"http://127.0.0.1:1/", @"GET", NSURLErrorCannotConnectToHost, "refused");
    load(@"http://no-such-host.invalid/", @"GET", NSURLErrorCannotFindHost, "unknown host");
    load([base stringByAppendingString:@"/short"], @"GET", NSURLErrorNetworkConnectionLost, "a body cut short");
    load([base stringByAppendingString:@"/no-body"], @"GET", NSURLErrorNetworkConnectionLost, "no body at all");
    load([base stringByAppendingString:@"/nothing"], @"GET", NSURLErrorNetworkConnectionLost, "closed without a response");
    load([base stringByAppendingString:@"/exact"], @"GET", 0, "the whole body");
    load([base stringByAppendingString:@"/until-close"], @"GET", 0, "a body without a length");
    load([base stringByAppendingString:@"/head"], @"HEAD", 0, "HEAD");
    load([base stringByAppendingString:@"/not-modified"], @"GET", 0, "304");

    printf("%s, %d failures\n", failures == 0 ? "PASS" : "FAIL", failures);
    [pool release];
    return failures != 0;
}
