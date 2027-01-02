/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// NSURLSessionStreamTask: a TCP connection read and written in order, on a pair of socket streams in the run loop of the URL
// loader thread. Errors and the order of the delegate messages were observed on macOS 26.7.3 and 27.3 and are pinned by
// tests/nsurlsession-stream-task.m.

#import "NSCFURLSession.h"

#import <Foundation/NSArray.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDate.h>
#import <Foundation/NSDateInterval.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSError.h>
#import <Foundation/NSException.h>
#import <Foundation/NSLock.h>
#import <Foundation/NSNetServices.h>
#import <Foundation/NSRunLoop.h>
#import <Foundation/NSStream.h>
#import <Foundation/NSString.h>
#import <Foundation/NSTimer.h>
#import <Foundation/NSURL.h>
#import <Foundation/NSURLConnection.h>
#import <Foundation/NSURLError.h>
#import <Foundation/NSURLRequest.h>
#import <CFNetwork/CFNetwork.h>
#include <errno.h>

@interface NSURLConnection (NSURLSessionLoader)
+ (CFRunLoopRef)resourceLoaderRunLoop;
@end

@interface NSURLSessionTaskMetrics (NSURLSessionLoader)
- (id)_initWithTaskInterval:(NSDateInterval *)interval redirectCount:(NSUInteger)redirectCount;
@end

@interface __NSCFURLSession (StreamTaskDelegate)
- (id)_delegateForTask:(NSURLSessionTask *)task respondingTo:(SEL)selector;
- (void)_addDelegateBlock:(void (^)(void))block;
- (void)_taskDidFinish:(NSURLSessionTask *)task;
@end

static void performOnLoaderThread(void (^block)(void))
{
    CFRunLoopRef runLoop = [NSURLConnection resourceLoaderRunLoop];
    CFRunLoopPerformBlock(runLoop, kCFRunLoopDefaultMode, block);
    CFRunLoopWakeUp(runLoop);
}

static NSError *posixError(int code)
{
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
}

typedef enum {
    kOperationTransfer,
    kOperationClose,
    // These wait for everything asked for before, and everything asked for later waits for them.
    kOperationSecure,
    kOperationCapture,
} OperationKind;

// Something the program asked for. Each side of the connection does its operations in order.
@interface _NSURLSessionStreamOperation : NSObject {
@public
    OperationKind _kind;
    NSUInteger _least, _most;
    NSMutableData *_data;
    NSUInteger _written;
    NSTimeInterval _timeout;
    NSTimer *_timer;
    void (^_readHandler)(NSData *data, BOOL atEOF, NSError *error);
    void (^_writeHandler)(NSError *error);
}
@end

@implementation _NSURLSessionStreamOperation
- (void)dealloc
{
    [_data release];
    [_readHandler release];
    [_writeHandler release];
    [super dealloc];
}
@end

@interface __NSCFURLSessionStreamTask () <NSStreamDelegate>
- (void)_open;
- (void)_proceed;
- (void)_finishWithError:(NSError *)error;
@end

@implementation __NSCFURLSession (StreamTask)

- (NSURLSessionStreamTask *)_streamTaskWithHost:(NSString *)host port:(NSInteger)port service:(NSNetService *)service
{
    [_lock lock];
    if (_invalid)
    {
        [_lock unlock];
        [NSException raise:NSGenericException format:@"Task created in a session that has been invalidated"];
    }
    __NSCFURLSessionStreamTask *task = [[__NSCFURLSessionStreamTask alloc] _initWithSession:self host:host port:port service:service identifier:_nextTaskIdentifier++];
    [_tasks addObject:task];
    [_lock unlock];
    return [task autorelease];
}

- (NSURLSessionStreamTask *)streamTaskWithHostName:(NSString *)hostname port:(NSInteger)port
{
    if (hostname == nil)
        [NSException raise:NSInvalidArgumentException format:@"Cannot create a stream task without a host name"];
    return [self _streamTaskWithHost:hostname port:port service:nil];
}

- (NSURLSessionStreamTask *)streamTaskWithNetService:(NSNetService *)service
{
    if (service == nil)
        [NSException raise:NSInvalidArgumentException format:@"Cannot create a stream task without a service"];
    return [self _streamTaskWithHost:nil port:0 service:service];
}

@end

@implementation __NSCFURLSessionStreamTask

- (id)_initWithSession:(__NSCFURLSession *)session host:(NSString *)host port:(NSInteger)port service:(NSNetService *)service identifier:(NSUInteger)identifier
{
    self = [super init];
    if (self)
    {
        _session = [session retain];
        _host = [host copy];
        _port = port;
        _service = [service retain];
        _taskIdentifier = identifier;
        _state = NSURLSessionTaskStateSuspended;
        _suspendCount = 1;
        _priority = NSURLSessionTaskPriorityDefault;
        _reads = [[NSMutableArray alloc] init];
        _writes = [[NSMutableArray alloc] init];
        _settings = [[_NSURLSessionTaskSettings alloc] init];
        if (host != nil)
        {
            // macOS makes up such a request; an IPv6 address needs its brackets.
            NSString *name = [host rangeOfString:@":"].location != NSNotFound ? [NSString stringWithFormat:@"[%@]", host] : host;
            NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://%@:%ld", name, (long)port]];
            _request = url != nil ? [[NSURLRequest alloc] initWithURL:url] : nil;
        }
    }
    return self;
}

- (void)dealloc
{
    [_session release];
    [_host release];
    [_service release];
    [_request release];
    [_taskDescription release];
    [_error release];
    [_delegate release];
    [_settings release];
    [_reads release];
    [_writes release];
    [_input release];
    [_output release];
    [_failure release];
    [super dealloc];
}

#define LOCKED_GETTER(type, name, ivar) \
- (type)name \
{ \
    @synchronized(self) { return ivar; } \
}

#define LOCKED_OBJECT_GETTER(type, name, ivar) \
- (type)name \
{ \
    @synchronized(self) { return [[ivar retain] autorelease]; } \
}

- (_NSURLSessionTaskSettings *)_settings
{
    return _settings;
}

- (NSUInteger)taskIdentifier
{
    return _taskIdentifier;
}

- (NSURLRequest *)originalRequest
{
    return _request;
}

- (NSURLRequest *)currentRequest
{
    return _request;
}

- (NSURLResponse *)response
{
    return nil;
}

// macOS counts nothing for a stream task.
- (int64_t)countOfBytesReceived { return 0; }
- (int64_t)countOfBytesSent { return 0; }
- (int64_t)countOfBytesExpectedToSend { return 0; }
- (int64_t)countOfBytesExpectedToReceive { return 0; }

LOCKED_OBJECT_GETTER(NSError *, error, _error)
LOCKED_OBJECT_GETTER(NSString *, taskDescription, _taskDescription)
LOCKED_OBJECT_GETTER(id <NSURLSessionTaskDelegate>, delegate, _delegate)
LOCKED_GETTER(NSURLSessionTaskState, state, _state)
LOCKED_GETTER(float, priority, _priority)

- (void)setTaskDescription:(NSString *)taskDescription
{
    NSString *copy = [taskDescription copy];
    NSString *old;
    @synchronized(self)
    {
        old = _taskDescription;
        _taskDescription = copy;
    }
    [old release];
}

- (void)setDelegate:(id <NSURLSessionTaskDelegate>)delegate
{
    id old;
    [delegate retain];
    @synchronized(self)
    {
        old = _delegate;
        _delegate = delegate;
    }
    [old release];
}

- (void)setPriority:(float)priority
{
    // As for the other tasks: a value outside 0 to 1 is ignored.
    if (priority < 0 || priority > 1)
        return;
    @synchronized(self)
    {
        _priority = priority;
    }
}

- (NSURLSessionTaskMetrics *)_incompleteTaskMetrics
{
    NSDate *now = [NSDate date];
    NSDateInterval *interval = [[[NSDateInterval alloc] initWithStartDate:_startDate != 0 ? [NSDate dateWithTimeIntervalSinceReferenceDate:_startDate] : now endDate:now] autorelease];
    return [[[NSURLSessionTaskMetrics alloc] _initWithTaskInterval:interval redirectCount:0] autorelease];
}

- (void)resume
{
    @synchronized(self)
    {
        if (_state == NSURLSessionTaskStateCompleted || _state == NSURLSessionTaskStateCanceling || _suspendCount == 0)
            return;
        if (--_suspendCount > 0)
            return;
        _state = NSURLSessionTaskStateRunning;
    }
    performOnLoaderThread(^{
        [self _open];
        [self _proceed];
    });
}

- (void)suspend
{
    @synchronized(self)
    {
        if (_state == NSURLSessionTaskStateCompleted || _state == NSURLSessionTaskStateCanceling)
            return;
        if (++_suspendCount == 1)
            _state = NSURLSessionTaskStateSuspended;
    }
}

- (void)cancel
{
    @synchronized(self)
    {
        if (_state == NSURLSessionTaskStateCompleted || _state == NSURLSessionTaskStateCanceling)
            return;
        _state = NSURLSessionTaskStateCanceling;
    }
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:@"cancelled" forKey:NSLocalizedDescriptionKey];
    if ([_request URL] != nil)
    {
        [info setObject:[_request URL] forKey:NSURLErrorFailingURLErrorKey];
        [info setObject:[[_request URL] absoluteString] forKey:NSURLErrorFailingURLStringErrorKey];
    }
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:info];
    performOnLoaderThread(^{ [self _finishWithError:error]; });
}

- (void)readDataOfMinLength:(NSUInteger)minBytes maxLength:(NSUInteger)maxBytes timeout:(NSTimeInterval)timeout completionHandler:(void (^)(NSData *data, BOOL atEOF, NSError *error))completionHandler
{
    _NSURLSessionStreamOperation *operation = [[[_NSURLSessionStreamOperation alloc] init] autorelease];
    operation->_kind = kOperationTransfer;
    operation->_least = minBytes;
    operation->_most = MAX(minBytes, maxBytes);
    operation->_timeout = timeout;
    operation->_data = [[NSMutableData alloc] init];
    operation->_readHandler = [completionHandler copy];
    [self _enqueue:operation reads:YES writes:NO];
}

- (void)writeData:(NSData *)data timeout:(NSTimeInterval)timeout completionHandler:(void (^)(NSError *error))completionHandler
{
    _NSURLSessionStreamOperation *operation = [[[_NSURLSessionStreamOperation alloc] init] autorelease];
    operation->_kind = kOperationTransfer;
    operation->_timeout = timeout;
    operation->_data = [[NSMutableData alloc] initWithData:data];
    operation->_writeHandler = [completionHandler copy];
    [self _enqueue:operation reads:NO writes:YES];
}

- (void)_enqueueKind:(OperationKind)kind reads:(BOOL)reads writes:(BOOL)writes
{
    _NSURLSessionStreamOperation *operation = [[[_NSURLSessionStreamOperation alloc] init] autorelease];
    operation->_kind = kind;
    [self _enqueue:operation reads:reads writes:writes];
}

- (void)captureStreams
{
    [self _enqueueKind:kOperationCapture reads:YES writes:YES];
}

- (void)closeWrite
{
    [self _enqueueKind:kOperationClose reads:NO writes:YES];
}

- (void)closeRead
{
    [self _enqueueKind:kOperationClose reads:YES writes:NO];
}

- (void)startSecureConnection
{
    [self _enqueueKind:kOperationSecure reads:YES writes:YES];
}

// Deprecated: TLS 1.3 has no way back to an unencrypted connection, and it does nothing here.
- (void)stopSecureConnection
{
}

#pragma mark - On the loader thread

- (void)_enqueue:(_NSURLSessionStreamOperation *)operation reads:(BOOL)reads writes:(BOOL)writes
{
    performOnLoaderThread(^{
        if (reads)
            [_reads addObject:operation];
        if (writes)
            [_writes addObject:operation];
        [self _startTimerOf:operation];
        [self _proceed];
    });
}

// Counted from the moment of the request, or from the task's start.
- (void)_startTimerOf:(_NSURLSessionStreamOperation *)operation
{
    // Documented: a timeout of 0 is none.
    if (!_opened || _done || operation->_timer != nil || !(operation->_timeout > 0))
        return;
    // The timer holds the task and the operation until it fires or is invalidated.
    operation->_timer = [NSTimer timerWithTimeInterval:operation->_timeout target:self selector:@selector(_timedOut:) userInfo:operation repeats:NO];
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), (CFRunLoopTimerRef)operation->_timer, kCFRunLoopDefaultMode);
}

// As on macOS, the connection is of no use afterwards: this and every later read and write fails, while the task goes on running.
- (void)_timedOut:(NSTimer *)timer
{
    [self _failWithError:posixError(ETIMEDOUT)];
}

- (void)_open
{
    if (_opened || _done)
        return;
    _opened = YES;
    _startDate = CFAbsoluteTimeGetCurrent();
    for (_NSURLSessionStreamOperation *operation in [[_reads copy] autorelease])
        [self _startTimerOf:operation];
    for (_NSURLSessionStreamOperation *operation in [[_writes copy] autorelease])
        [self _startTimerOf:operation];

    if (_service != nil)
    {
        NSInputStream *input = nil;
        NSOutputStream *output = nil;
        [_service getInputStream:&input outputStream:&output];
        _input = input;
        _output = output;
    }
    else
    {
        CFStreamCreatePairWithSocketToHost(kCFAllocatorDefault, (CFStringRef)_host, (UInt32)_port, (CFReadStreamRef *)&_input, (CFWriteStreamRef *)&_output);
    }
    if (_input == nil || _output == nil)
    {
        [self _finishWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotConnectToHost userInfo:nil]];
        return;
    }
    NSStream *streams[] = { _input, _output };
    for (int i = 0; i < 2; i++)
    {
        [streams[i] setDelegate:self];
        [streams[i] scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
    }
    [_input open];
    [_output open];
}

- (void)stream:(NSStream *)stream handleEvent:(NSStreamEvent)event
{
    if (_done)
        return;
    if (event == NSStreamEventErrorOccurred)
    {
        NSError *error = [stream streamError];
        // The name could not be resolved.
        if ([[error domain] isEqualToString:(NSString *)kCFErrorDomainCFNetwork])
            error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotFindHost userInfo:[NSDictionary dictionaryWithObject:error forKey:NSUnderlyingErrorKey]];
        [self _finishWithError:error != nil ? error : posixError(EIO)];
        return;
    }
    if (event == NSStreamEventEndEncountered && stream == _input)
        _inputEnded = YES;
    [self _proceed];
}

static void removeFirst(NSMutableArray *operations)
{
    _NSURLSessionStreamOperation *operation = [operations objectAtIndex:0];
    [operation->_timer invalidate];
    operation->_timer = nil;
    [operations removeObjectAtIndex:0];
}

- (void)_answerRead:(_NSURLSessionStreamOperation *)operation atEOF:(BOOL)atEOF error:(NSError *)error
{
    void (^handler)(NSData *, BOOL, NSError *) = operation->_readHandler;
    if (handler == nil)
        return;
    NSData *data = error == nil && [operation->_data length] != 0 ? operation->_data : nil;
    [_session _addDelegateBlock:^{ handler(data, atEOF, error); }];
}

- (void)_answerWrite:(_NSURLSessionStreamOperation *)operation error:(NSError *)error
{
    void (^handler)(NSError *) = operation->_writeHandler;
    if (handler != nil)
        [_session _addDelegateBlock:^{ handler(error); }];
}

// Fails what is waiting, and everything that is asked for from now on.
- (void)_failWithError:(NSError *)error
{
    if (_failure == nil)
        _failure = [error retain];
    while ([_reads count] != 0)
    {
        [self _answerRead:[_reads objectAtIndex:0] atEOF:NO error:_failure];
        removeFirst(_reads);
    }
    while ([_writes count] != 0)
    {
        [self _answerWrite:[_writes objectAtIndex:0] error:_failure];
        removeFirst(_writes);
    }
}

- (void)_tellDelegate:(SEL)selector
{
    [_session _addDelegateBlock:^{
        id delegate = [_session _delegateForTask:self respondingTo:selector];
        [delegate performSelector:selector withObject:_session withObject:self];
    }];
}

// YES if the operation was done.
- (BOOL)_doRead:(_NSURLSessionStreamOperation *)operation
{
    if (operation->_kind == kOperationClose)
    {
        if (!_readClosed)
            [self _tellDelegate:@selector(URLSession:readClosedForStreamTask:)];
        _readClosed = YES;
        return YES;
    }
    if (_readClosed)
    {
        [self _answerRead:operation atEOF:NO error:posixError(ENOTCONN)];
        return YES;
    }
    NSMutableData *data = operation->_data;
    while ([data length] < operation->_most && !_inputEnded && [_input hasBytesAvailable])
    {
        uint8_t buffer[16384];
        NSInteger count = [_input read:buffer maxLength:MIN(sizeof(buffer), operation->_most - [data length])];
        if (count < 0)
            return NO; // the stream reports the error
        if (count == 0)
            _inputEnded = YES;
        [data appendBytes:buffer length:count];
    }
    if ([data length] < MAX(operation->_least, 1) && operation->_most != 0 && !_inputEnded)
        return NO;
    [self _answerRead:operation atEOF:_inputEnded error:nil];
    return YES;
}

- (BOOL)_doWrite:(_NSURLSessionStreamOperation *)operation
{
    if (operation->_kind == kOperationClose)
    {
        if (!_writeClosed)
        {
            [_output setDelegate:nil];
            [_output close];
            // The pair shares the socket, so closing one stream does not end its side.
            NSData *handle = [_input propertyForKey:(NSString *)kCFStreamPropertySocketNativeHandle];
            if ([handle length] == sizeof(CFSocketNativeHandle))
                shutdown(*(const CFSocketNativeHandle *)[handle bytes], SHUT_WR);
            [self _tellDelegate:@selector(URLSession:writeClosedForStreamTask:)];
        }
        _writeClosed = YES;
        return YES;
    }
    if (_writeClosed)
    {
        [self _answerWrite:operation error:posixError(ENOTCONN)];
        return YES;
    }
    NSUInteger length = [operation->_data length];
    while (operation->_written < length)
    {
        if (![_output hasSpaceAvailable])
            return NO;
        NSInteger count = [_output write:(const uint8_t *)[operation->_data bytes] + operation->_written maxLength:length - operation->_written];
        if (count <= 0)
            return NO; // the stream reports the error
        operation->_written += count;
    }
    [self _answerWrite:operation error:nil];
    return YES;
}

- (BOOL)_isSuspended
{
    @synchronized(self)
    {
        return _suspendCount > 0;
    }
}

- (void)_proceed
{
    if (_failure != nil)
    {
        [self _failWithError:_failure];
        return;
    }
    if (!_opened || [self _isSuspended])
        return;
    for (BOOL again = YES; again && !_done;)
    {
        again = NO;
        _NSURLSessionStreamOperation *read = [_reads count] != 0 ? [_reads objectAtIndex:0] : nil;
        _NSURLSessionStreamOperation *write = [_writes count] != 0 ? [_writes objectAtIndex:0] : nil;
        if (read != nil && read == write)
        {
            BOOL captures = read->_kind == kOperationCapture;
            // Streams are handed over, and TLS starts, once there is a connection.
            if (captures && [_input streamStatus] == NSStreamStatusOpening)
                return;
            removeFirst(_reads);
            removeFirst(_writes);
            if (captures)
                [self _handOverStreams];
            else
                [self _secure];
            again = YES;
            continue;
        }
        if (read != nil && read->_kind <= kOperationClose && [self _doRead:read])
        {
            removeFirst(_reads);
            again = YES;
        }
        if (write != nil && write->_kind <= kOperationClose && [self _doWrite:write])
        {
            removeFirst(_writes);
            again = YES;
        }
    }
}

- (void)_secure
{
    if (_secure)
        return;
    _secure = YES;
    NSMutableDictionary *settings = [NSMutableDictionary dictionaryWithObject:(id)kCFStreamSocketSecurityLevelNegotiatedSSL forKey:(NSString *)kCFStreamSSLLevel];
    NSString *name = _host != nil ? _host : [_service hostName];
    if (name != nil)
        [settings setObject:name forKey:(NSString *)kCFStreamSSLPeerName];
    // The streams share the setting. They report an error of the handshake as any other.
    if (![_input setProperty:settings forKey:(NSString *)kCFStreamPropertySSLSettings])
        [self _finishWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorSecureConnectionFailed userInfo:nil]];
}

- (void)_detachStreams
{
    NSStream *streams[] = { _input, _output };
    for (int i = 0; i < 2; i++)
    {
        [streams[i] setDelegate:nil];
        [streams[i] removeFromRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
    }
}

// As on macOS, the delegate gets streams that are not open yet, and no message about the task's end.
- (void)_handOverStreams
{
    [self _detachStreams];
    NSInputStream *input = [_input autorelease];
    NSOutputStream *output = [_output autorelease];
    _input = nil;
    _output = nil;
    NSData *handle = [input propertyForKey:(NSString *)kCFStreamPropertySocketNativeHandle];
    // The state of a TLS connection is in the streams, so then they are handed over as they are.
    if (!_secure && [handle length] == sizeof(CFSocketNativeHandle))
    {
        CFSocketNativeHandle copy = dup(*(const CFSocketNativeHandle *)[handle bytes]);
        NSInputStream *newInput = nil;
        NSOutputStream *newOutput = nil;
        if (copy >= 0)
            CFStreamCreatePairWithSocket(kCFAllocatorDefault, copy, (CFReadStreamRef *)&newInput, (CFWriteStreamRef *)&newOutput);
        if (newInput != nil && newOutput != nil)
        {
            [newInput setProperty:(id)kCFBooleanTrue forKey:(NSString *)kCFStreamPropertyShouldCloseNativeSocket];
            [newOutput setProperty:(id)kCFBooleanTrue forKey:(NSString *)kCFStreamPropertyShouldCloseNativeSocket];
            [input close];
            [output close];
            input = [newInput autorelease];
            output = [newOutput autorelease];
        }
    }
    _done = YES;
    [self _failWithError:posixError(ENOTCONN)];
    @synchronized(self)
    {
        _state = NSURLSessionTaskStateCompleted;
    }
    [_session _addDelegateBlock:^{
        id delegate = [_session _delegateForTask:self respondingTo:@selector(URLSession:streamTask:didBecomeInputStream:outputStream:)];
        [delegate URLSession:_session streamTask:self didBecomeInputStream:input outputStream:output];
        [self setDelegate:nil];
        [_session _taskDidFinish:self];
    }];
}

- (void)_finishWithError:(NSError *)error
{
    if (_done)
        return;
    _done = YES;
    [self _detachStreams];
    [_input close];
    [_output close];
    [_failure release];
    _failure = nil;
    [self _failWithError:error];
    @synchronized(self)
    {
        _state = NSURLSessionTaskStateCompleted;
        _error = [error retain];
    }
    NSURLSessionTaskMetrics *metrics = [self _incompleteTaskMetrics];
    [_session _addDelegateBlock:^{
        id delegate = [_session _delegateForTask:self respondingTo:@selector(URLSession:task:didFinishCollectingMetrics:)];
        [delegate URLSession:_session task:self didFinishCollectingMetrics:metrics];
        delegate = [_session _delegateForTask:self respondingTo:@selector(URLSession:task:didCompleteWithError:)];
        [delegate URLSession:_session task:self didCompleteWithError:error];
        [self setDelegate:nil];
        [_session _taskDidFinish:self];
    }];
}

@end
