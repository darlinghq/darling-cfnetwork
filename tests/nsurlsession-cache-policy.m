/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// The URL cache of a session: the configuration's URLCache and requestCachePolicy, the policy of a request, and the delegate's
// URLSession:dataTask:willCacheResponse:completionHandler:.
#include "loopback-http-server.h"

static void answer(int fd, const char *path, const char *head)
{
    static int serial;
    NSString *body = [NSString stringWithFormat:@"%d", __sync_add_and_fetch(&serial, 1)];
    NSString *control = @"max-age=3600";
    if (strstr(path, "no-store") != NULL)
        control = @"no-store";
    else if (strstr(path, "stale") != NULL)
        control = @"max-age=0";
    char date[64];
    time_t now = time(NULL);
    strftime(date, sizeof(date), "%a, %d %b %Y %H:%M:%S GMT", gmtime(&now));
    writeText(fd, [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nDate: %s\r\nCache-Control: %@\r\nContent-Type: text/plain\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@",
        date, control, (unsigned long)[body length], body]);
}

static NSURLSessionConfiguration *configurationWithCache(NSURLCache **cache)
{
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    *cache = [[[NSURLCache alloc] initWithMemoryCapacity:4 << 20 diskCapacity:0 diskPath:nil] autorelease];
    [configuration setURLCache:*cache];
    return configuration;
}

static NSString *load(NSURLSession *session, NSURLRequest *request, NSInteger *code)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSString *body = nil;
    __block NSInteger errorCode = 0;
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error == nil)
            body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        errorCode = [error code];
        dispatch_semaphore_signal(done);
    }] resume];
    CHECK(waitFor(done), "%s: the completion handler was not called", text([request URL]));
    if (code != NULL)
        *code = errorCode;
    // the response is stored after the task has completed
    usleep(200000);
    return [body autorelease];
}

static NSURLRequest *requestWithPolicy(NSString *path, NSURLRequestCachePolicy policy)
{
    return [NSURLRequest requestWithURL:serverURL(path) cachePolicy:policy timeoutInterval:20];
}

@interface Delegate : NSObject <NSURLSessionDataDelegate> {
@public
    dispatch_semaphore_t _completed;
    int _asked;
    BOOL _refuses, _changes;
    NSMutableData *_data;
}
@end

@implementation Delegate
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data
{
    [_data appendData:data];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task willCacheResponse:(NSCachedURLResponse *)proposed completionHandler:(void (^)(NSCachedURLResponse *))completionHandler
{
    _asked++;
    CHECK([[proposed data] isEqual:_data], "willCacheResponse: other data than the task received");
    if (_refuses)
        completionHandler(nil);
    else if (_changes)
        completionHandler([[[NSCachedURLResponse alloc] initWithResponse:[proposed response] data:[@"changed" dataUsingEncoding:NSUTF8StringEncoding]] autorelease]);
    else
        completionHandler(proposed);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    dispatch_semaphore_signal(_completed);
}
@end

static int askedFor(NSString *path, BOOL refuses, BOOL changes, NSURLCache **cache)
{
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    delegate->_completed = dispatch_semaphore_create(0);
    delegate->_data = [NSMutableData data];
    delegate->_refuses = refuses;
    delegate->_changes = changes;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configurationWithCache(cache) delegate:delegate delegateQueue:nil];
    [[session dataTaskWithURL:serverURL(path)] resume];
    CHECK(waitFor(delegate->_completed), "%s: the task did not complete", [path UTF8String]);
    usleep(200000);
    int asked = delegate->_asked;
    [session finishTasksAndInvalidate];
    return asked;
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    startServer();
    NSURLCache *cache;
    NSInteger code;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configurationWithCache(&cache)];

    // the protocol's rules: a fresh response comes from the cache
    NSURLRequest *fresh = [NSURLRequest requestWithURL:serverURL(@"/fresh")];
    NSString *first = load(session, fresh, NULL);
    CHECK([cache cachedResponseForRequest:fresh] != nil, "a fresh response was not stored");
    CHECK([load(session, fresh, NULL) isEqual:first] && requestsFor("/fresh") == 1, "a fresh response was loaded again");
    NSCachedURLResponse *stored = [[[NSCachedURLResponse alloc] initWithResponse:[[cache cachedResponseForRequest:fresh] response] data:[@"mine" dataUsingEncoding:NSUTF8StringEncoding]] autorelease];
    [cache storeCachedResponse:stored forRequest:fresh];
    CHECK([load(session, fresh, NULL) isEqual:@"mine"], "a response the program stored was not used");

    // the request's policy
    CHECK(![load(session, requestWithPolicy(@"/fresh", NSURLRequestReloadIgnoringLocalCacheData), NULL) isEqual:@"mine"] && requestsFor("/fresh") == 2, "ignoring the cache did not load");
    CHECK([load(session, requestWithPolicy(@"/stale", NSURLRequestUseProtocolCachePolicy), NULL) length] != 0, "no body");
    load(session, requestWithPolicy(@"/stale", NSURLRequestUseProtocolCachePolicy), NULL);
    CHECK(requestsFor("/stale") == 2, "a stale response was used: %d requests", requestsFor("/stale"));
    load(session, requestWithPolicy(@"/stale", NSURLRequestReturnCacheDataElseLoad), NULL);
    printf("stale response with ReturnCacheDataElseLoad: %d requests\n", requestsFor("/stale"));
    CHECK(requestsFor("/stale") == 2, "ReturnCacheDataElseLoad loaded although there was a stored response");
    CHECK(load(session, requestWithPolicy(@"/absent", NSURLRequestReturnCacheDataDontLoad), &code) == nil && requestsFor("/absent") == 0, "ReturnCacheDataDontLoad loaded");
    printf("ReturnCacheDataDontLoad without a stored response: error %ld\n", (long)code);
    CHECK(code == NSURLErrorResourceUnavailable, "error %ld", (long)code);
    load(session, requestWithPolicy(@"/no-store", NSURLRequestUseProtocolCachePolicy), NULL);
    CHECK([cache cachedResponseForRequest:[NSURLRequest requestWithURL:serverURL(@"/no-store")]] == nil, "a no-store response was stored");

    // the configuration's policy
    NSURLSessionConfiguration *configuration = configurationWithCache(&cache);
    [configuration setRequestCachePolicy:NSURLRequestReturnCacheDataDontLoad];
    NSURLSession *offline = [NSURLSession sessionWithConfiguration:configuration];
    CHECK(load(offline, [NSURLRequest requestWithURL:serverURL(@"/policy")], &code) == nil && code == NSURLErrorResourceUnavailable, "the configuration's policy was not used: error %ld", (long)code);
    CHECK(load(offline, requestWithPolicy(@"/policy", NSURLRequestReloadIgnoringLocalCacheData), &code) != nil, "the request's policy did not win: error %ld", (long)code);

    // no cache at all
    configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    [configuration setURLCache:nil];
    NSURLSession *uncached = [NSURLSession sessionWithConfiguration:configuration];
    load(uncached, [NSURLRequest requestWithURL:serverURL(@"/uncached")], NULL);
    load(uncached, [NSURLRequest requestWithURL:serverURL(@"/uncached")], NULL);
    CHECK(requestsFor("/uncached") == 2, "a session without a cache sent %d requests", requestsFor("/uncached"));

    // the delegate
    NSURLRequest *asked = [NSURLRequest requestWithURL:serverURL(@"/asked")];
    CHECK(askedFor(@"/asked", NO, NO, &cache) == 1, "willCacheResponse was not called once");
    CHECK([cache cachedResponseForRequest:asked] != nil, "an accepted response was not stored");
    CHECK(askedFor(@"/asked", YES, NO, &cache) == 1, "willCacheResponse was not called once");
    CHECK([cache cachedResponseForRequest:asked] == nil, "a refused response was stored");
    askedFor(@"/asked", NO, YES, &cache);
    CHECK([[[cache cachedResponseForRequest:asked] data] isEqual:[@"changed" dataUsingEncoding:NSUTF8StringEncoding]], "the delegate's response was not stored");
    CHECK(askedFor(@"/no-store", NO, NO, &cache) == 0, "willCacheResponse was called for a no-store response");
    [pool drain];
    return finish();
}
