//
//  NSURLConnection.m
//  Foundation
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#import <Foundation/NSURLConnection.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSURL.h>
#import <Foundation/NSData.h>
#import <Foundation/NSError.h>
#import <Foundation/NSURLCredential.h>
#import <Foundation/NSURLRequest.h>
#import <Foundation/NSURLResponse.h>
#import <Foundation/NSRunLoop.h>
#import <Foundation/NSStream.h>
#import <Foundation/NSOperation.h>
#import <Foundation/NSURLProtocol.h>
#import "NSURLAuthenticationChallengeInternal.h"
#import "NSURLConnectionInternal.h"
#import "NSURLProtectionSpaceInternal.h"
#import "NSURLProtocolInternal.h"
#import "NSURLRequestInternal.h"
#import "NSURLResponseInternal.h"
#import "NSURLCacheInternal.h"
#import <Foundation/NSObjectInternal.h>
#import <CFNetwork/CFURLConnection.h>
#import <CoreFoundation/CFData.h>
#import <Foundation/NSURLError.h>
#include <dispatch/dispatch.h>
#include <pthread.h>

@interface NSObject (NSURLConnectionDataLengthDelegate)
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data lengthReceived:(long long)lengthReceived;
@end

#if !__BLOCKS__
#define __block
#endif

@interface NSURLConnection (ResourceLoader)
+ (CFRunLoopRef)resourceLoaderRunLoop;
@end

@implementation NSURLConnectionInternal

#if __BLOCKS__
// A connection with a delegate queue calls its delegate one message at a time and in order, even on a queue that
// runs several operations at once: the next call is put on the queue once the previous one returned (observed on
// macOS 10.14.4, tests/nsurlconnection-delegate-queue-serial.m). WebKit's resource loader relies on it: its
// delegate drops data that comes before the response.
- (void)_addDelegateOperation:(NSOperation *)operation
{
    BOOL submit;
    @synchronized (self) {
        if (_pendingDelegateOperations == nil) {
            _pendingDelegateOperations = [[NSMutableArray alloc] init];
        }
        [_pendingDelegateOperations addObject:operation];
        submit = !_delegateOperationQueued;
        _delegateOperationQueued = YES;
    }
    if (submit) {
        [self _submitNextDelegateOperation];
    }
}

- (void)_submitNextDelegateOperation
{
    NSOperation *next;
    @synchronized (self) {
        if ([_pendingDelegateOperations count] == 0) {
            _delegateOperationQueued = NO;
            return;
        }
        next = [[_pendingDelegateOperations objectAtIndex:0] retain];
        [_pendingDelegateOperations removeObjectAtIndex:0];
    }
    // The completion block keeps the connection alive until it submitted the next call.
    [next setCompletionBlock:^{
        [self _submitNextDelegateOperation];
    }];
    [_delegateQueue addOperation:next];
    [next release];
}

- (void)_callBlock:(void(^)(void))block async:(BOOL)async
{
    if (_delegateQueue == nil) {
        block();
    } else {
        NSBlockOperation *operation = [NSBlockOperation blockOperationWithBlock:block];
        [self _addDelegateOperation:operation];
        if (!async) {
            [operation waitUntilFinished];
        }
    }
}
#endif /* __BLOCKS__ */

// An HTTP load answers an NSHTTPURLResponse; any other load (a file) answers a plain NSURLResponse.
static NSURLResponse *responseForCFURLResponse(CFURLResponseRef response)
{
    if (response != NULL && !CFURLResponseIsHTTPResponse(response))
        return [NSURLResponse _responseWithCFURLResponse:response];
    return [NSHTTPURLResponse _responseWithCFURLResponse:response];
}

static Boolean canAuth(const void *info, CFURLProtectionSpaceRef cfspace)
{
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return false;
    }

    NSURLProtectionSpace *space = [[NSURLProtectionSpace alloc] _initWithCFURLProtectionSpace:cfspace];
    __block Boolean canAuth = false;
#if __BLOCKS__
    void (^canAuthBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        BOOL auth = [connectionInternal->_delegate connection:connectionInternal->_connection canAuthenticateAgainstProtectionSpace:space];
        canAuth = auth ? true : false;
        [space release];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        canAuthBlock();
    } else {
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:canAuthBlock];
        [connectionInternal _addDelegateOperation:op];
        [op waitUntilFinished];
    }
#else
    }
#endif
    return canAuth;
}

static void cancelledAuthChallenge(const void *info, CFURLAuthChallengeRef cfchallenge)
{
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

    NSURLAuthenticationChallenge *challenge = [[NSURLAuthenticationChallenge alloc] _initWithCFAuthChallenge:cfchallenge sender:connectionInternal];
#if __BLOCKS__
    void (^cancelBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        [connectionInternal->_delegate connection:connectionInternal->_connection didCancelAuthenticationChallenge:challenge];
        [challenge release];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        cancelBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:cancelBlock]];
    }
#else
    }
#endif
}

static void failed(const void *info, CFErrorRef cferror)
{
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

    NSError *error = (NSError *)cferror;
#if __BLOCKS__
    void (^failBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        [connectionInternal->_delegate connection:connectionInternal->_connection didFailWithError:error];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        failBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:failBlock]];
    }
#else
    }
#endif

    // invalidating here should be okay even for the block operation
    // because the delegate and _connection are retained by the block.
    [connectionInternal _invalidate];

}

static void receivedAuthChallenge(const void *info, CFURLAuthChallengeRef cfchallenge)
{
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

    NSURLAuthenticationChallenge *challenge = [[NSURLAuthenticationChallenge alloc] _initWithCFAuthChallenge:cfchallenge sender:connectionInternal];
#if __BLOCKS__
    void (^receiveBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        [connectionInternal->_delegate connection:connectionInternal->_connection didReceiveAuthenticationChallenge:challenge];
        [challenge release];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        receiveBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:receiveBlock]];
    }
#else
    }
#endif
}

static void sendRequestForAuthChallenge(const void *info, CFURLAuthChallengeRef cfchallenge)
{
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

    NSURLAuthenticationChallenge *challenge = [[NSURLAuthenticationChallenge alloc] _initWithCFAuthChallenge:cfchallenge sender:connectionInternal];
#if __BLOCKS__
    void (^sendBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        [connectionInternal->_delegate connection:connectionInternal->_connection willSendRequestForAuthenticationChallenge:challenge];
        [challenge release];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        sendBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:sendBlock]];
    }
#else
    }
#endif
}

static Boolean useCredentialStorage(const void *info)
{
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return false;
    }

    __block Boolean useStorage = false;
#if __BLOCKS__
    void (^storeBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        BOOL store = [connectionInternal->_delegate connectionShouldUseCredentialStorage:connectionInternal->_connection];
        useStorage = store ? true : false;
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        storeBlock();
    } else {
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:storeBlock];
        [connectionInternal _addDelegateOperation:op];
        [op waitUntilFinished];
    }
#else
    }
#endif
    return useStorage;
}

static CFURLRequestRef redirect(const void *info, CFURLRequestRef request, CFURLResponseRef response) {
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return NULL;
    }

    __block NSURLRequest *redirection = nil;
#if __BLOCKS__
    void (^redirectBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        NS_AUTORELEASEPOOL_BEGIN
            NSURLRequest *urlRequest = [[NSURLRequest alloc] _initWithCFURLRequest:request];
            NSHTTPURLResponse *urlResponse = [NSHTTPURLResponse _responseWithCFURLResponse:response];
            redirection = [[connectionInternal->_delegate connection:connectionInternal->_connection willSendRequest:urlRequest redirectResponse:urlResponse] retain];
            [urlRequest release];
        NS_AUTORELEASEPOOL_END
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        redirectBlock();
    } else {
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:redirectBlock];
        [connectionInternal _addDelegateOperation:op];
        [op waitUntilFinished];
    }
#else
    }
#endif
    CFURLRequestRef result = [[redirection autorelease] _CFURLRequest];
    
    if (result != NULL)
    {
        return CFRetain(result);
    }
    else
    {
        return NULL;
    }
}

static void response(const void *info, CFURLResponseRef response) {
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

#if __BLOCKS__
    void (^responseBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        NS_AUTORELEASEPOOL_BEGIN
            NSURLResponse *urlResponse = responseForCFURLResponse(response);
            [connectionInternal->_delegate connection:connectionInternal->_connection didReceiveResponse:urlResponse];
        NS_AUTORELEASEPOOL_END
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        responseBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:responseBlock]];
    }
#else
    }
#endif
}

// QUIRK: a delegate that implements the private -connection:didReceiveData:lengthReceived: gets each piece of data
// through it, and not through -connection:didReceiveData: even when it implements that too; lengthReceived is the
// length of the piece. WebKit's resource loader implements only this method. Not documented. Evidence: black-box
// observation on macOS 10.14.4 (x86_64), file: and data: URLs (tier 2).
// Test: tests/nsurlconnection-data-length-received.m
void __NSURLConnectionDeliverData(id delegate, NSURLConnection *connection, NSData *data)
{
    if ([delegate respondsToSelector:@selector(connection:didReceiveData:lengthReceived:)]) {
        [delegate connection:connection didReceiveData:data lengthReceived:(long long)[data length]];
    } else if ([delegate respondsToSelector:@selector(connection:didReceiveData:)]) {
        [delegate connection:connection didReceiveData:data];
    }
}

BOOL __NSURLConnectionDelegateTakesData(id delegate)
{
    return [delegate respondsToSelector:@selector(connection:didReceiveData:lengthReceived:)]
        || [delegate respondsToSelector:@selector(connection:didReceiveData:)];
}

static void data(const void *info, CFDataRef cfdata) {
    NSData *data = (NSData *)cfdata;
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

#if __BLOCKS__
    void (^dataBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        __NSURLConnectionDeliverData(connectionInternal->_delegate, connectionInternal->_connection, data);
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        dataBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:dataBlock]];
    }
#else
    }
#endif
}

static CFReadStreamRef newBodyStream(const void *info, CFURLRequestRef request) {
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return NULL;
    }

    __block CFReadStreamRef stream = nil;
    NSURLRequest *urlRequest = [[NSURLRequest alloc] _initWithCFURLRequest:request];
#if __BLOCKS__
    void (^newBodyStreamBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        stream = (CFReadStreamRef)[connectionInternal->_delegate connection:connectionInternal->_connection needNewBodyStream:urlRequest];
        [urlRequest release];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        newBodyStreamBlock();
    } else {
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:newBodyStreamBlock];
        [connectionInternal _addDelegateOperation:op];
        [op waitUntilFinished];
    }
#else
    }
#endif
    return stream;
}

static Boolean handledByProtocol(const void *info)
{
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || !connectionInternal->_protocol) {
        return false;
    }

    [connectionInternal->_protocol startLoading];
    [connectionInternal->_protocol stopLoading];
    return true;
}

static void sent(const void *info, CFIndex bytesWritten, CFIndex totalBytesWritten, CFIndex totalBytesExpectedToWrite) {
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

#if __BLOCKS__
    void (^sentBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        [connectionInternal->_delegate connection:connectionInternal->_connection didSendBodyData:(NSInteger)bytesWritten totalBytesWritten:(NSInteger)totalBytesWritten totalBytesExpectedToWrite:(NSInteger)totalBytesExpectedToWrite];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        sentBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:sentBlock]];
    }
#else
    }
#endif
}

static void finished(const void *info) {
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return;
    }

#if __BLOCKS__
    void (^finishedBlock)(void) = ^{
#else
    { // delegate queues are a Mac OS X 10.7 addition: the delegate is called right away
#endif
        [connectionInternal->_delegate connectionDidFinishLoading:connectionInternal->_connection];
#if __BLOCKS__
    };
    if (connectionInternal->_delegateQueue == nil) {
        finishedBlock();
    } else {
        [connectionInternal _addDelegateOperation:[NSBlockOperation blockOperationWithBlock:finishedBlock]];
    }
#else
    }
#endif

    [connectionInternal _invalidate];
}

static CFCachedURLResponseRef cache(const void *info, CFCachedURLResponseRef cachedResponse) {
    NSURLConnectionInternal *connectionInternal = [(_NSWeakRef *)info object];
    if (!connectionInternal || ![connectionInternal isConnectionActive]) {
        return NULL;
    }

    __block NSCachedURLResponse* response = nil;
#if __BLOCKS__
    [connectionInternal _callBlock:^{
        response = [[[NSCachedURLResponse alloc] _initWithCFCachedURLResponse:cachedResponse] autorelease];
        response = [connectionInternal->_delegate connection:connectionInternal->_connection
                                           willCacheResponse:response];
    } async:NO];
#else
    response = [[[NSCachedURLResponse alloc] _initWithCFCachedURLResponse:cachedResponse] autorelease];
    response = [connectionInternal->_delegate connection:connectionInternal->_connection
                                       willCacheResponse:response];
#endif
    return response._CFCachedURLResponse;
}

- (id)initWithInfo:(const struct InternalInit *)info
{
    // Initialize NSURLCache
    [NSURLCache sharedURLCache];

    self = [super init];
    if (self)
    {
        _connection = info->connection;
        _originalRequest = [info->request copy]; // this should be a deep copy?
        _delegate = info->delegate;
        _delegateQueue = info->queue;
        _scheduledInRunLoop = NO;
        _connectionProperties = [[NSMutableDictionary alloc] init];

        CFURLConnectionContext ctx = {
            .version = 0,
            .info = self,
            .retain = NULL,
            .release = NULL,
            .copyDescription = &CFCopyDescription,
            .equal = &CFEqual,
            .hash = &CFHash,
        };
        ctx.handledByProtocol = &handledByProtocol;
        if ([_delegate respondsToSelector:@selector(connection:canAuthenticateAgainstProtectionSpace:)])
        {
            ctx.canAuth = &canAuth;
        }
        if ([_delegate respondsToSelector:@selector(connection:didCancelAuthenticationChallenge:)])
        {
            ctx.cancelledAuthChallenge = &cancelledAuthChallenge;
        }
        if ([_delegate respondsToSelector:@selector(connection:didFailWithError:)])
        {
            ctx.failed = &failed;
        }
        if ([_delegate respondsToSelector:@selector(connection:didReceiveAuthenticationChallenge:)])
        {
            ctx.receivedAuthChallenge = &receivedAuthChallenge;
        }
        if ([_delegate respondsToSelector:@selector(connection:willSendRequestForAuthenticationChallenge:)])
        {
            ctx.sendRequestForAuthChallenge = &sendRequestForAuthChallenge;
        }
        if ([_delegate respondsToSelector:@selector(connectionShouldUseCredentialStorage:)])
        {
            ctx.useCredentialStorage = &useCredentialStorage;
        }

        _cfurlconnection = CFURLConnectionCreate(kCFAllocatorDefault, [_originalRequest _CFURLRequest], &ctx);
        CFURLConnectionHandlerContext handler = {
            .info = [[[_NSWeakRef alloc] initWithObject:self] autorelease],
            .retain = &CFRetain,
            .release = &CFRelease
        };
        if ([_delegate respondsToSelector:@selector(connection:willSendRequest:redirectResponse:)])
        {
            handler.redirect = &redirect;
        }
        if ([_delegate respondsToSelector:@selector(connection:didReceiveResponse:)])
        {
            handler.response = &response;
        }
        if (__NSURLConnectionDelegateTakesData(_delegate))
        {
            handler.data = &data;
        }
        if ([_delegate respondsToSelector:@selector(connection:needNewBodyStream:)])
        {
            handler.newBodyStream = &newBodyStream;
        }
        if ([_delegate respondsToSelector:@selector(connection:didSendBodyData:totalBytesWritten:totalBytesExpectedToWrite:)])
        {
            handler.sent = &sent;
        }
        if ([_delegate respondsToSelector:@selector(connectionDidFinishLoading:)])
        {
            handler.finished = &finished;
        }
        if ([_delegate respondsToSelector:@selector(connection:willCacheResponse:)])
        {
            handler.cache = &cache;
        }

        NSArray *registeredProtocols = [NSURLProtocol _registeredClasses];
        for (Class protocolClass in registeredProtocols) {
            if ([protocolClass canInitWithRequest:_originalRequest]) {
                NSCachedURLResponse *cachedResponse = [[NSURLCache sharedURLCache] cachedResponseForRequest:_originalRequest];
                NSURLRequest *requestForProtocol = [protocolClass canonicalRequestForRequest:_originalRequest];
                NSURLProtocolDefaultClient *client = [[NSURLProtocolDefaultClient alloc] init];
                client.connection = _connection;
                client.delegate = _delegate;
                NSURLProtocol *protocol = [[protocolClass alloc] initWithRequest:requestForProtocol cachedResponse:cachedResponse client:client];
                _protocol = [protocol retain];
                [client release];
                [protocol release];
                break;
            }
        }


        CFURLConnectionSetHandler(_cfurlconnection, &handler);
        if (info->startImmediately)
        {
            [self scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
            [self start];
        }
    }
    return self;
}

- (void)dealloc
{
    [_pendingDelegateOperations release];
    [_successorDelegate release];
    [_originalRequest release];
    [_protocol release];
    CFRelease(_cfurlconnection);
    [super dealloc];
}

- (void)_invalidate
{
    @synchronized (self) {
        if (_connectionActive) {
            _connectionActive = NO;
            [_delegate autorelease];
            [_connection release];
            _connection = nil;
            [self autorelease];
        }
    }
}

- (BOOL)isConnectionActive
{
    return _connectionActive;
}

- (void)setConnectionActive:(BOOL)active
{
    _connectionActive = active;
}

- (void)_setDelegateQueue:(NSOperationQueue *)queue
{
    _delegateQueue = queue;
}

- (void)_moveToConnection:(NSURLConnection *)connection delegate:(id<NSURLConnectionDataDelegate>)delegate
{
    @synchronized (self) {
        // both are retained while the connection is active, as in -start
        if (_connectionActive) {
            [_delegate autorelease];
            [delegate retain];
            [_connection autorelease];
            [connection retain];
        }
        [_successorDelegate autorelease];
        _successorDelegate = [delegate retain];
        _delegate = delegate;
        _connection = connection;
    }
}

- (NSURLRequest *)currentRequest
{
    return _currentRequest;
}

- (NSURLRequest *)originalRequest
{
    return _originalRequest;
}

- (NSDictionary *)_connectionProperties
{
    return _connectionProperties;
}

- (void)_setDefersCallbacks:(BOOL)defers
{
    __CFURLConnectionSetDefersCallbacks(_cfurlconnection, defers);
}

- (void)start
{
    if (!_connectionActive && _connection) {
        _connectionActive = YES;
        _delegate = [_delegate retain];
        _connection = [_connection retain];
        [self retain];
        if (!_scheduledInRunLoop && _delegateQueue != nil) {
            // Documented: a connection with a delegate queue calls its delegate on that queue, in place of
            // being scheduled in a run loop. It is serviced on the URL loader thread, so it loads whatever
            // the thread that started it does: blocks, or runs its run loop in another mode (observed on
            // macOS 26.7.3, tests/nsurlconnection-delegate-queue-blocked-thread.m).
            CFURLConnectionScheduleWithRunLoop(_cfurlconnection, [NSURLConnection resourceLoaderRunLoop], kCFRunLoopDefaultMode);
            _scheduledInRunLoop = YES;
        } else if (!_scheduledInRunLoop) {
            [self scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        }
        
        CFURLConnectionStart(_cfurlconnection);
    }
}

- (void)scheduleInRunLoop:(NSRunLoop *)aRunLoop forMode:(NSString *)mode
{
    CFURLConnectionScheduleWithRunLoop(_cfurlconnection, [aRunLoop getCFRunLoop], (CFStringRef)mode);
    _scheduledInRunLoop = YES;
}

- (void)unscheduleFromRunLoop:(NSRunLoop *)aRunLoop forMode:(NSString *)mode
{
    CFURLConnectionUnscheduleFromRunLoop(_cfurlconnection, [aRunLoop getCFRunLoop], (CFStringRef)mode);
    _scheduledInRunLoop = NO;
}

- (void)cancel
{
    [self _invalidate];

    CFURLConnectionCancel(_cfurlconnection);
}

@end

// The run loop of the thread that the URL loading system schedules its work on. The thread is
// started the first time the run loop is asked for, and runs it for the life of the process.
static CFRunLoopRef loaderRunLoop;
#if __BLOCKS__
static dispatch_semaphore_t loaderStarted;
#endif

static void loaderKeepAlive(void *info)
{
}

static void *loaderThreadMain(void *unused)
{
    pthread_setname_np("com.apple.NSURLConnectionLoader");
    loaderRunLoop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());

    // A run loop without sources returns at once; this one never fires.
    CFRunLoopSourceContext context = { .perform = loaderKeepAlive };
    CFRunLoopSourceRef source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
    CFRunLoopAddSource(loaderRunLoop, source, kCFRunLoopCommonModes);
    CFRelease(source);

#if __BLOCKS__
    dispatch_semaphore_signal(loaderStarted);
#endif
    while (true) {
        NS_AUTORELEASEPOOL_BEGIN
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0e10, false);
        NS_AUTORELEASEPOOL_END
    }
    return NULL;
}

@implementation NSURLConnection

// SPI. The run loop of the URL loader thread, a CFRunLoopRef: the same one for every caller, on a
// thread of its own named com.apple.NSURLConnectionLoader, running in the default mode (so in the
// common modes too). Observed on macOS 26.7.3.
+ (CFRunLoopRef)resourceLoaderRunLoop
{
    static __CFOnceToken once;
    CF_ONCE_BEGIN(once)
#if __BLOCKS__
        loaderStarted = dispatch_semaphore_create(0);
#endif
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
        pthread_t thread;
        if (pthread_create(&thread, &attributes, loaderThreadMain, NULL) == 0) {
#if __BLOCKS__
            dispatch_semaphore_wait(loaderStarted, DISPATCH_TIME_FOREVER);
#else
            while (loaderRunLoop == NULL) {
                usleep(1000);
            }
#endif
        }
        pthread_attr_destroy(&attributes);
    CF_ONCE_END(once);
    return loaderRunLoop;
}

+ (NSURLConnection*)connectionWithRequest:(NSURLRequest *)request delegate:(id<NSURLConnectionDelegate>)delegate
{
    return [[[NSURLConnection alloc] initWithRequest:request delegate:delegate startImmediately:YES] autorelease];
}

// The schemes the URL loading system loads itself, whether or not NSURLProtocol subclasses are registered.
static BOOL isBuiltInScheme(NSString *scheme)
{
    static NSString *const schemes[] = { @"http", @"https", @"file", @"ftp", @"data", @"about" };
    for (size_t idx = 0; idx < sizeof(schemes) / sizeof(schemes[0]); idx++) {
        if ([scheme caseInsensitiveCompare:schemes[idx]] == NSOrderedSame)
            return YES;
    }
    return NO;
}

+ (BOOL)canHandleRequest:(NSURLRequest *)request
{
    NSString *scheme = [[request URL] scheme];
    if (scheme == nil)
        return NO;
    if (isBuiltInScheme(scheme))
        return YES;
    return [NSURLProtocol _protocolClassForRequest:request] != Nil;
}

- (id)initWithRequest:(NSURLRequest *)request delegate:(id<NSURLConnectionDelegate>)delegate startImmediately:(BOOL)startImmediately
{
    self = [super init];
    if (self)
    {
        struct InternalInit info = {
            self,
            request,
            (id<NSURLConnectionDataDelegate>)delegate,
            nil,
            startImmediately,
            0
        };
        _internal = [[NSURLConnectionInternal alloc] initWithInfo:&info];
    }
    return self;
}

- (id)initWithRequest:(NSURLRequest *)request delegate:(id<NSURLConnectionDelegate>)delegate
{
    return [self initWithRequest:request delegate:delegate startImmediately:YES];
}

// SPI that WebKit's resource loader makes its connections with. Black-box observation on macOS 26.7.3
// (tests/nsurlconnection-webkit-spi.m): it behaves as -initWithRequest:delegate:startImmediately:, so a
// connection made with startImmediately NO loads once it is sent -start. The connection properties tune the
// socket streams and the timing data, and a nonzero maxContentLength limits the response; this implementation
// has neither, so they are not used. A connection consults the URL cache as usual.
- (id)_initWithRequest:(NSURLRequest *)request delegate:(id)delegate usesCache:(BOOL)usesCache maxContentLength:(long long)maxContentLength startImmediately:(BOOL)startImmediately connectionProperties:(NSDictionary *)connectionProperties
{
    return [self initWithRequest:request delegate:delegate startImmediately:startImmediately];
}

// SPI: the timing data of the load. macOS returns nil for a connection made without timing options; no timing
// data is collected here, so it is always nil.
- (NSDictionary *)_timingData
{
    return nil;
}

// SPI: while YES, the delegate gets no callbacks; the ones held back are delivered in order once it is NO again
// (observed on macOS 26.7.3, tests/nsurlconnection-webkit-spi.m). WebKit defers its loads with it.
- (void)setDefersCallbacks:(BOOL)defers
{
    [_internal _setDefersCallbacks:defers];
}

- (NSURLConnection *)_connectionTakingOverLoadWithDelegate:(id<NSURLConnectionDataDelegate>)delegate
{
    NSURLConnection *successor = [[NSURLConnection alloc] init];
    successor->_internal = _internal;
    _internal = nil;
    [successor->_internal _moveToConnection:successor delegate:delegate];
    return [successor autorelease];
}

- (void)dealloc
{
    [_internal release];
    [super dealloc];
}

- (NSURLRequest *)originalRequest
{
    return [_internal originalRequest];
}

- (NSURLRequest *)currentRequest
{
    return [_internal currentRequest];
}

- (void)start
{
    [_internal start];
}

- (void)cancel
{
    [_internal cancel];
}

- (void)scheduleInRunLoop:(NSRunLoop *)aRunLoop forMode:(NSString *)mode
{
    [_internal scheduleInRunLoop:aRunLoop forMode:mode];
}

- (void)unscheduleFromRunLoop:(NSRunLoop *)aRunLoop forMode:(NSString *)mode
{
    [_internal unscheduleFromRunLoop:aRunLoop forMode:mode];
}

- (void)setDelegateQueue:(NSOperationQueue*)queue
{
    [_internal _setDelegateQueue:queue];
}

@end

@implementation NSURLConnection (NSURLConnectionSynchronousLoading)

+ (NSData *)sendSynchronousRequest:(NSURLRequest *)request returningResponse:(NSURLResponse **)response error:(NSError **)error
{
    if ([request URL] == nil)
    {
        if (error)
        {
            *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadURL userInfo:nil];
        }

        return nil;
    }

    CFDataRef data = NULL;
    CFErrorRef err = NULL;
    CFMutableURLRequestRef req = CFURLRequestCreateMutableCopy(kCFAllocatorDefault, [request _CFURLRequest]);
    CFURLResponseRef resp = NULL;
    if (!CFURLConnectionSendSynchronousRequest(req, &data, &resp, &err))
    {
        if (error)
        {
            *error = [[(NSError *)err retain] autorelease];
        }
        if (data != NULL)
        {
            CFRelease(data);
        }
        data = NULL;
    }
    if (response)
    {
        *response = resp ? responseForCFURLResponse(resp) : NULL;
    }
    if (resp != NULL)
    {
        CFRelease(resp);
    }
    if (err != NULL)
    {
        CFRelease(err);
    }
    CFRelease(req);
    return [(NSData *)data autorelease];
}

@end

#if __BLOCKS__ /* the queued loading is a Mac OS X 10.7 interface */
@implementation NSURLConnection (NSURLConnectionQueuedLoading)

+ (void)sendAsynchronousRequest:(NSURLRequest *)request queue:(NSOperationQueue *)queue completionHandler:(void (^)(NSURLResponse*, NSData*, NSError*))handler
{
    if ([request URL] == nil)
    {
        if (handler)
        {
            handler(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadURL userInfo:nil]);
        }

        return;
    }

    CFMutableURLRequestRef req = CFURLRequestCreateMutableCopy(kCFAllocatorDefault, [request _CFURLRequest]);
    CFURLConnectionSendAsynchronousRequest(req, ^(CFURLResponseRef response, CFDataRef data, CFErrorRef error) {
        NSURLResponse *resp = responseForCFURLResponse(response);
        NSData *d = (NSData *)data;
        NSError *err = (NSError *)error;
        [queue addOperationWithBlock:^{
            handler(resp, d, err);
        }];
    });
    CFRelease(req);
}

@end
#endif /* __BLOCKS__ */
