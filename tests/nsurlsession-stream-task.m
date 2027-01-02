/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// NSURLSessionStreamTask: reads, writes, end of file, timeouts, closing each side, handing over the streams, errors and
// cancellation, on a loopback connection.
#include "loopback-http-server.h"

// The peer: echoes each line; "end" shuts down its writing side, "drop" closes the connection, "flood" sends a lot.
static void answer(int fd, const char *path, const char *head)
{
}

static int echoPort;
static char received[65536];
static volatile int receivedLength;
static volatile BOOL peerSawEnd;

static void *servePeer(void *argument)
{
    int fd = (int)(intptr_t)argument;
    char line[256];
    size_t length = 0;
    char byte;
    while (read(fd, &byte, 1) == 1)
    {
        if (receivedLength < (int)sizeof(received) - 1)
            received[receivedLength++] = byte;
        if (length < sizeof(line) - 1)
            line[length++] = byte;
        if (byte != '\n')
            continue;
        line[length] = '\0';
        if (strcmp(line, "end\n") == 0)
            shutdown(fd, SHUT_WR);
        else if (strcmp(line, "drop\n") == 0)
            break;
        else
            writeBytes(fd, line, length);
        length = 0;
    }
    if (strcmp(line, "drop\n") != 0)
        peerSawEnd = YES;
    close(fd);
    return NULL;
}

static void *acceptPeers(void *argument)
{
    int listener = (int)(intptr_t)argument;
    for (;;)
    {
        int fd = accept(listener, NULL, NULL);
        pthread_t thread;
        if (fd >= 0 && pthread_create(&thread, NULL, servePeer, (void *)(intptr_t)fd) == 0)
            pthread_detach(thread);
    }
    return NULL;
}

@interface Delegate : NSObject <NSURLSessionStreamDelegate> {
@public
    dispatch_semaphore_t _completed, _streamsGiven, _invalid;
    NSMutableArray *_events;
    NSInputStream *_input;
    NSOutputStream *_output;
    NSError *_error;
}
@end

@implementation Delegate
- (id)init
{
    self = [super init];
    _completed = dispatch_semaphore_create(0);
    _streamsGiven = dispatch_semaphore_create(0);
    _invalid = dispatch_semaphore_create(0);
    _events = [[NSMutableArray alloc] init];
    return self;
}
- (void)add:(NSString *)event
{
    @synchronized(self) { [_events addObject:event]; }
}
- (NSString *)log
{
    @synchronized(self) { return [_events componentsJoinedByString:@","]; }
}
- (void)URLSession:(NSURLSession *)session readClosedForStreamTask:(NSURLSessionStreamTask *)task { [self add:@"read closed"]; }
- (void)URLSession:(NSURLSession *)session writeClosedForStreamTask:(NSURLSessionStreamTask *)task { [self add:@"write closed"]; }
- (void)URLSession:(NSURLSession *)session streamTask:(NSURLSessionStreamTask *)task didBecomeInputStream:(NSInputStream *)input outputStream:(NSOutputStream *)output
{
    [self add:@"streams"];
    _input = [input retain];
    _output = [output retain];
    dispatch_semaphore_signal(_streamsGiven);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    _error = [error retain];
    [self add:[NSString stringWithFormat:@"completed %ld", (long)[error code]]];
    dispatch_semaphore_signal(_completed);
}
- (void)URLSession:(NSURLSession *)session didBecomeInvalidWithError:(NSError *)error { dispatch_semaphore_signal(_invalid); }
@end

static NSURLSession *sessionWith(Delegate **delegate)
{
    *delegate = [[[Delegate alloc] init] autorelease];
    return [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration] delegate:*delegate delegateQueue:nil];
}

typedef struct { NSData *data; BOOL atEOF; NSError *error; BOOL called; } Read;

static Read readFrom(NSURLSessionStreamTask *task, NSUInteger least, NSUInteger most, NSTimeInterval timeout)
{
    __block Read result = { nil, NO, nil, NO };
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [task readDataOfMinLength:least maxLength:most timeout:timeout completionHandler:^(NSData *data, BOOL atEOF, NSError *error) {
        result = (Read){ [data retain], atEOF, [error retain], YES };
        dispatch_semaphore_signal(done);
    }];
    CHECK(waitFor(done), "a read handler was not called");
    return result;
}

static NSError *writeTo(NSURLSessionStreamTask *task, const char *bytes)
{
    __block NSError *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [task writeData:[NSData dataWithBytes:bytes length:strlen(bytes)] timeout:5 completionHandler:^(NSError *error) {
        result = [error retain];
        dispatch_semaphore_signal(done);
    }];
    CHECK(waitFor(done), "a write handler was not called");
    return [result autorelease];
}

static BOOL is(NSData *data, const char *bytes)
{
    return [data length] == strlen(bytes) && memcmp([data bytes], bytes, [data length]) == 0;
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    startServer();
    pthread_t thread;
    pthread_create(&thread, NULL, acceptPeers, (void *)(intptr_t)listenOnLoopback(&echoPort));

    Delegate *delegate;
    NSURLSession *session = sessionWith(&delegate);
    NSURLSessionStreamTask *task = [session streamTaskWithHostName:@"127.0.0.1" port:echoPort];
    CHECK([task isKindOfClass:[NSURLSessionStreamTask class]], "the task is a %s", object_getClassName(task));
    printf("new task: request %s, state %ld\n", text([task originalRequest]), (long)[task state]);
    CHECK([task state] == NSURLSessionTaskStateSuspended, "a new task is not suspended");
    [task resume];
    CHECK(writeTo(task, "hello\n") == nil, "write failed");
    Read got = readFrom(task, 1, 100, 5);
    CHECK(is(got.data, "hello\n") && !got.atEOF && got.error == nil, "echo: %s eof %d error %s", text(got.data), got.atEOF, text(got.error));
    // at least the minimum, at most the maximum, and the rest stays for the next read
    writeTo(task, "abcdefgh\n");
    got = readFrom(task, 3, 4, 5);
    CHECK([got.data length] >= 3 && [got.data length] <= 4 && memcmp([got.data bytes], "abcd", [got.data length]) == 0, "bounded read: %s", text(got.data));
    Read rest = readFrom(task, 9 - [got.data length], 100, 5);
    CHECK([got.data length] + [rest.data length] == 9, "the rest: %s", text(rest.data));
    printf("counts: sent %lld received %lld\n", [task countOfBytesSent], [task countOfBytesReceived]);
    // reads and writes keep their order
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSMutableString *order = [NSMutableString string];
    for (int i = 0; i < 3; i++)
    {
        [task readDataOfMinLength:2 maxLength:2 timeout:5 completionHandler:^(NSData *data, BOOL atEOF, NSError *error) {
            [order appendFormat:@"%.1s", (const char *)[data bytes]];
            dispatch_semaphore_signal(done);
        }];
    }
    writeTo(task, "1\n2\n3\n");
    for (int i = 0; i < 3; i++)
        CHECK(waitFor(done), "queued read %d was not called", i);
    CHECK([order isEqual:@"123"], "queued reads: %s", text(order));

    // a read that times out
    got = readFrom(task, 1, 10, 0.5);
    printf("read timeout: data %lu eof %d error %s %ld\n", (unsigned long)[got.data length], got.atEOF, text([got.error domain]), (long)[got.error code]);
    CHECK([got.error code] == ETIMEDOUT && [[got.error domain] isEqual:NSPOSIXErrorDomain], "read timeout: %s", text(got.error));
    NSError *error = writeTo(task, "after\n");
    CHECK([error code] == ETIMEDOUT && [task state] == NSURLSessionTaskStateRunning, "a write after a read timeout: %s, state %ld", text(error), (long)[task state]);
    [session invalidateAndCancel];
    CHECK(waitFor(delegate->_invalid), "the session did not become invalid");
    printf("after a timeout and cancel: %s\n", text([delegate log]));

    // the peer ends its side: a read gets the rest with atEOF, writing goes on
    session = sessionWith(&delegate);
    task = [session streamTaskWithHostName:@"127.0.0.1" port:echoPort];
    [task resume];
    writeTo(task, "last\nend\n");
    got = readFrom(task, 100, 200, 5);
    CHECK(is(got.data, "last\n") && got.error == nil, "end of file: %s eof %d error %s", text(got.data), got.atEOF, text(got.error));
    Read again = readFrom(task, 1, 10, 5);
    printf("read after the end: data %lu eof %d error %ld\n", (unsigned long)[again.data length], again.atEOF, (long)[again.error code]);
    CHECK([again.data length] == 0 && again.atEOF && again.error == nil, "a read after the end: eof %d error %s", again.atEOF, text(again.error));
    // closing what is left ends the connection
    int before = receivedLength;
    [task writeData:[NSData dataWithBytes:"bye\n" length:4] timeout:5 completionHandler:^(NSError *writeError) {
        CHECK(writeError == nil, "a write before closeWrite: %s", text(writeError));
    }];
    [task closeWrite];
    for (int i = 0; i < 100 && receivedLength < before + 4; i++)
        usleep(20000);
    CHECK(receivedLength == before + 4, "closeWrite lost a write");
    usleep(300000);
    printf("end, then closeWrite: %s, peer saw end %d\n", text([delegate log]), peerSawEnd);
    CHECK([[delegate log] rangeOfString:@"write closed"].location != NSNotFound, "no writeClosedForStreamTask");
    error = writeTo(task, "late\n");
    CHECK([error code] == ENOTCONN, "a write after closeWrite: %s", text(error));
    [session invalidateAndCancel];

    // closeRead
    session = sessionWith(&delegate);
    task = [session streamTaskWithHostName:@"127.0.0.1" port:echoPort];
    [task resume];
    writeTo(task, "x\n");
    [task closeRead];
    usleep(300000);
    got = readFrom(task, 1, 10, 1);
    printf("closeRead: %s; a read: data %lu eof %d error %ld\n", text([delegate log]), (unsigned long)[got.data length], got.atEOF, (long)[got.error code]);
    CHECK([[delegate log] rangeOfString:@"read closed"].location != NSNotFound, "no readClosedForStreamTask");
    CHECK([got.data length] == 0 && [got.error code] == ENOTCONN, "a read after closeRead: %s", text(got.error));
    [session invalidateAndCancel];

    // the streams
    session = sessionWith(&delegate);
    task = [session streamTaskWithHostName:@"127.0.0.1" port:echoPort];
    [task resume];
    writeTo(task, "one\n");
    got = readFrom(task, 4, 4, 5);
    [task captureStreams];
    CHECK(waitFor(delegate->_streamsGiven), "no streams");
    usleep(500000);
    // the task is done with it and tells the delegate nothing more
    CHECK([[delegate log] isEqual:@"streams"], "captureStreams: %s", text([delegate log]));
    printf("captureStreams: state %ld\n", (long)[task state]);
    CHECK([delegate->_input streamStatus] == NSStreamStatusNotOpen && [delegate->_output streamStatus] == NSStreamStatusNotOpen, "the streams are open already");
    [delegate->_input open];
    [delegate->_output open];
    CHECK([delegate->_output write:(const uint8_t *)"two\n" maxLength:4] == 4, "writing to the stream: %s", text([delegate->_output streamError]));
    uint8_t buffer[16];
    [delegate->_input scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
    for (int i = 0; i < 100 && ![delegate->_input hasBytesAvailable]; i++)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    NSInteger count = [delegate->_input read:buffer maxLength:sizeof(buffer)];
    CHECK(count == 4 && memcmp(buffer, "two\n", 4) == 0, "reading from the stream: %ld %s", (long)count, text([delegate->_input streamError]));
    [delegate->_input close];
    [delegate->_output close];
    [session invalidateAndCancel];
    CHECK(waitFor(delegate->_invalid), "the session did not become invalid after captureStreams");

    // cancellation with a read outstanding: every handler is called, once
    session = sessionWith(&delegate);
    task = [session streamTaskWithHostName:@"127.0.0.1" port:echoPort];
    [task resume];
    writeTo(task, "x\n");
    readFrom(task, 2, 2, 5);
    __block int handlers = 0;
    __block NSInteger code = 0;
    for (int i = 0; i < 2; i++)
    {
        [task readDataOfMinLength:1 maxLength:10 timeout:20 completionHandler:^(NSData *data, BOOL atEOF, NSError *readError) {
            handlers++;
            code = [readError code];
            dispatch_semaphore_signal(done);
        }];
    }
    usleep(100000);
    [task cancel];
    CHECK(waitFor(done) && waitFor(done), "the handlers of a cancelled task were not called");
    CHECK(waitFor(delegate->_completed), "a cancelled task did not complete");
    printf("cancelled: %s, handlers %d, code %ld\n", text([delegate log]), handlers, (long)code);
    CHECK([delegate->_error code] == NSURLErrorCancelled, "cancelled: %s", text(delegate->_error));
    CHECK(code == NSURLErrorCancelled, "a read of a cancelled task: %ld", (long)code);
#ifdef DARLING
    // macOS 10.14.4 does not call these handlers, 26.7.3 and 27.3 do
    got = readFrom(task, 1, 1, 1);
    CHECK(got.error != nil, "a read after the end of the task");
    CHECK(writeTo(task, "x") != nil, "a write after the end of the task");
#endif

    // nobody listens
    int closedPort;
    close(listenOnLoopback(&closedPort));
    session = sessionWith(&delegate);
    task = [session streamTaskWithHostName:@"127.0.0.1" port:closedPort];
    [task resume];
    got = readFrom(task, 1, 10, 3);
    printf("refused: read error %s %ld\n", text([got.error domain]), (long)[got.error code]);
    CHECK([got.error code] == ECONNREFUSED && [[got.error domain] isEqual:NSPOSIXErrorDomain], "a read from a refused connection: %s", text(got.error));
    CHECK(waitFor(delegate->_completed), "a refused task did not complete");
    CHECK([delegate->_error code] == ECONNREFUSED, "refused: %s", text(delegate->_error));
    [pool drain];
    return finish();
}
