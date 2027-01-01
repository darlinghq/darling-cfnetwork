/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
#import <Foundation/Foundation.h>
#include <assert.h>

@interface LocalURLProtocol : NSURLProtocol
@end

@implementation LocalURLProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request
{
    return [[[request URL] host] isEqualToString:@"127.0.0.1"];
}
@end

static void checkSettings(void) API_AVAILABLE(macos(13.0));

static void checkSettings(void)
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"http://127.0.0.1:1/"]];
    assert(![request requiresDNSSECValidation]);
    [request setRequiresDNSSECValidation:YES];
    NSURLRequest *immutable = [[request copy] autorelease];
    assert([immutable requiresDNSSECValidation]);
    [request setRequiresDNSSECValidation:NO];
    assert([immutable requiresDNSSECValidation]);

    NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:immutable requiringSecureCoding:YES error:NULL];
    NSURLRequest *decoded = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSURLRequest class] fromData:archive error:NULL];
    assert([decoded requiresDNSSECValidation]);

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSOperationQueue *queue = [[[NSOperationQueue alloc] init] autorelease];
    [queue setMaxConcurrentOperationCount:1];
    [configuration setRequiresDNSSECValidation:YES];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:nil delegateQueue:queue];
    [configuration setRequiresDNSSECValidation:NO];
    assert([[session configuration] requiresDNSSECValidation]);

    __block NSUInteger callbacks = 0;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        assert([NSOperationQueue currentQueue] == queue);
        // nothing listens there: the setting makes no error of its own
        assert(data == nil && response == nil);
        assert([error code] == NSURLErrorCannotConnectToHost);
        ++callbacks;
    }];

    assert([LocalURLProtocol canInitWithTask:task]);
    NSURLProtocol *protocol = [[[LocalURLProtocol alloc] initWithTask:task cachedResponse:nil client:nil] autorelease];
    assert([protocol task] == task);
    assert([[[protocol request] URL] isEqual:[request URL]]);
    [task setCountOfBytesClientExpectsToReceive:48];
    [task setCountOfBytesClientExpectsToSend:4];
    [task setEarliestBeginDate:[NSDate distantPast]];
    assert([task countOfBytesClientExpectsToReceive] == 48);
    assert([task countOfBytesClientExpectsToSend] == 4);
    assert([[task earliestBeginDate] isEqual:[NSDate distantPast]]);
    assert([task progress] != nil);

    [task resume];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while ([task state] != NSURLSessionTaskStateCompleted && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    [session finishTasksAndInvalidate];
    [queue waitUntilAllOperationsAreFinished];
    assert(callbacks == 1);
}

int main(void)
{
    @autoreleasepool {
        if (@available(macOS 13.0, *))
            checkSettings();
    }
    return 0;
}
