/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// The protocolClasses of a session configuration: the session asks them before its own loader, and a task gets what the
// NSURLProtocol object tells its client.
#include "loopback-http-server.h"

static void answer(int fd, const char *path, const char *head)
{
    NSString *marked = headerField(head, "X-Marked");
    NSString *body = [NSString stringWithFormat:@"server %@", marked != nil ? marked : @"plain"];
    writeText(fd, [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@", (unsigned long)[body length], body]);
}

static int started, stopped, freed;
static BOOL sawTask = YES;
static BOOL canonicalSeen;

@interface MineProtocol : NSURLProtocol
@end

@implementation MineProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request
{
    return [[[request URL] scheme] isEqualToString:@"mine"] || [[[request URL] path] hasPrefix:@"/mine"];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request
{
    if (![[[request URL] path] hasSuffix:@"canonical"])
        return request;
    NSMutableURLRequest *changed = [[request mutableCopy] autorelease];
    [changed setValue:@"yes" forHTTPHeaderField:@"X-Canonical"];
    return changed;
}
- (void)startLoading
{
    if ([[[[self request] URL] path] hasSuffix:@"canonical"])
        canonicalSeen = [[self request] valueForHTTPHeaderField:@"X-Canonical"] != nil;
    __sync_add_and_fetch(&started, 1);
    // not on macOS 10.14.4
    if ([self respondsToSelector:@selector(task)])
        sawTask = [self task] != nil;
    NSString *path = [[[self request] URL] path];
    if ([path hasSuffix:@"fail"])
    {
        [[self client] URLProtocol:self didFailWithError:[NSError errorWithDomain:@"MineDomain" code:42 userInfo:nil]];
        return;
    }
    if ([path hasSuffix:@"hang"])
        return;
    if ([path hasSuffix:@"timer"])
    {
        // older classes load with timers and connections of the run loop they are started on
        [NSTimer scheduledTimerWithTimeInterval:0.05 target:self selector:@selector(answer) userInfo:nil repeats:NO];
        return;
    }
    if ([path hasSuffix:@"redirect"])
    {
        NSHTTPURLResponse *response = [[[NSHTTPURLResponse alloc] initWithURL:[[self request] URL] statusCode:302 HTTPVersion:@"HTTP/1.1" headerFields:nil] autorelease];
        [[self client] URLProtocol:self wasRedirectedToRequest:[NSURLRequest requestWithURL:serverURL(@"/target")] redirectResponse:response];
        [[self client] URLProtocol:self didFailWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]];
        return;
    }
    [self answer];
}
- (void)answer
{
    NSHTTPURLResponse *response = [[[NSHTTPURLResponse alloc] initWithURL:[[self request] URL] statusCode:203 HTTPVersion:@"HTTP/1.1"
        headerFields:[NSDictionary dictionaryWithObject:@"yes" forKey:@"X-Mine"]] autorelease];
    [[self client] URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [[self client] URLProtocol:self didLoadData:[@"my " dataUsingEncoding:NSUTF8StringEncoding]];
    [[self client] URLProtocol:self didLoadData:[@"data" dataUsingEncoding:NSUTF8StringEncoding]];
    [[self client] URLProtocolDidFinishLoading:self];
}
- (void)stopLoading
{
    __sync_add_and_fetch(&stopped, 1);
}
- (void)dealloc
{
    __sync_add_and_fetch(&freed, 1);
    [super dealloc];
}
@end

static NSURLSessionConfiguration *configuration(void)
{
    NSURLSessionConfiguration *result = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSMutableArray *classes = [NSMutableArray arrayWithObject:[MineProtocol class]];
    [classes addObjectsFromArray:[result protocolClasses]];
    [result setProtocolClasses:classes];
    return result;
}

static NSString *load(NSURLSession *session, NSURL *url, NSURLResponse **responseOut, NSError **errorOut)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSString *body = nil;
    __block NSURLResponse *gotResponse = nil;
    __block NSError *gotError = nil;
    [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error == nil)
            body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        gotResponse = [response retain];
        gotError = [error retain];
        dispatch_semaphore_signal(done);
    }] resume];
    CHECK(waitFor(done), "%s: the completion handler was not called", text(url));
    if (responseOut != NULL)
        *responseOut = [gotResponse autorelease];
    if (errorOut != NULL)
        *errorOut = [gotError autorelease];
    return [body autorelease];
}

@interface Delegate : NSObject <NSURLSessionDownloadDelegate, NSURLSessionDataDelegate> {
@public
    dispatch_semaphore_t _completed;
    NSMutableArray *_events;
}
@end

@implementation Delegate
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler
{
    [_events addObject:@"response"];
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data
{
    if (![[_events lastObject] isEqual:@"data"])
        [_events addObject:@"data"];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler
{
    [_events addObject:@"redirect"];
    completionHandler(request);
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didFinishDownloadingToURL:(NSURL *)location
{
    NSString *file = [NSString stringWithContentsOfURL:location encoding:NSUTF8StringEncoding error:NULL];
    [_events addObject:[@"file " stringByAppendingString:file != nil ? file : @"nil"]];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    [_events addObject:error != nil ? [NSString stringWithFormat:@"error %ld", (long)[error code]] : @"done"];
    dispatch_semaphore_signal(_completed);
}
@end

static NSString *events(BOOL download, NSURL *url, BOOL cancels)
{
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    delegate->_completed = dispatch_semaphore_create(0);
    delegate->_events = [NSMutableArray array];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration() delegate:delegate delegateQueue:nil];
    NSURLSessionTask *task = download ? (NSURLSessionTask *)[session downloadTaskWithURL:url] : [session dataTaskWithURL:url];
    int before = started;
    [task resume];
    if (cancels)
    {
        for (int i = 0; i < 100 && started == before; i++)
            usleep(20000);
        [session invalidateAndCancel];
    }
    CHECK(waitFor(delegate->_completed), "%s: the task did not complete", text(url));
    [session finishTasksAndInvalidate];
    return [delegate->_events componentsJoinedByString:@","];
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    startServer();
    NSURLResponse *response;
    NSError *error;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration()];

    CHECK([load(session, [NSURL URLWithString:@"mine://host/a"], &response, &error) isEqual:@"my data"], "own scheme: error %s", text(error));
    CHECK([(NSHTTPURLResponse *)response statusCode] == 203, "own scheme: response %s", text(response));
    CHECK(sawTask, "the protocol object has no task");
    CHECK([load(session, [NSURL URLWithString:@"mine://host/timer"], NULL, &error) isEqual:@"my data"], "answering from a timer: error %s", text(error));
    load(session, [NSURL URLWithString:@"mine://host/canonical"], NULL, &error);
    CHECK(canonicalSeen, "the request of canonicalRequestForRequest: was not used");
    CHECK([load(session, serverURL(@"/mine"), NULL, &error) isEqual:@"my data"] && requestsFor("/mine") == 0, "an http URL the class takes was loaded from the server");
    CHECK([load(session, serverURL(@"/other"), NULL, &error) isEqual:@"server plain"], "an http URL the class does not take: error %s", text(error));
    CHECK(load(session, [NSURL URLWithString:@"mine://host/fail"], NULL, &error) == nil && [error code] == 42 && [[error domain] isEqual:@"MineDomain"], "failure: %s", text(error));
    CHECK([load(session, [NSURL URLWithString:@"mine://host/redirect"], NULL, &error) isEqual:@"server plain"], "redirect: error %s", text(error));

    // without the class
    NSURLSession *other = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    CHECK(load(other, [NSURL URLWithString:@"mine://host/a"], NULL, &error) == nil && [error code] == NSURLErrorUnsupportedURL, "a class of another session was used: %s", text(error));

    // registered for the process: the shared session uses it, other sessions do not
    [NSURLProtocol registerClass:[MineProtocol class]];
    CHECK([load([NSURLSession sharedSession], [NSURL URLWithString:@"mine://host/a"], NULL, &error) isEqual:@"my data"], "shared session: error %s", text(error));
    NSURLSession *afterwards = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    NSString *body = load(afterwards, [NSURL URLWithString:@"mine://host/a"], NULL, &error);
    printf("registered class in a session made afterwards: %s\n", body != nil ? "used" : "not used");
    [NSURLProtocol unregisterClass:[MineProtocol class]];

    NSString *log = events(NO, [NSURL URLWithString:@"mine://host/a"], NO);
    CHECK([log isEqual:@"response,data,done"], "delegate: %s", text(log));
    log = events(NO, [NSURL URLWithString:@"mine://host/redirect"], NO);
    CHECK([log isEqual:@"redirect,response,data,done"], "redirect: %s", text(log));
    log = events(YES, [NSURL URLWithString:@"mine://host/a"], NO);
    CHECK([log isEqual:@"file my data,done"], "download: %s", text(log));
    log = events(NO, [NSURL URLWithString:@"mine://host/hang"], YES);
    CHECK([log isEqual:@"error -999"], "cancelled: %s", text(log));
    [pool drain];
    // stopLoading and the release come after the task's completion
    for (int i = 0; i < 100 && (stopped < started || freed < started); i++)
        usleep(20000);
    printf("started %d, stopped %d, freed %d\n", started, stopped, freed);
    CHECK(stopped == started, "stopLoading: %d of %d", stopped, started);
    return finish();
}
