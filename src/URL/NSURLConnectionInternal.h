#import <Foundation/NSURLConnection.h>
#import <Foundation/NSURLAuthenticationChallenge.h>
#import "NSURLProtocolInternal.h"
#import <CFNetwork/CFURLConnection.h>

@class NSMutableDictionary;
@class NSMutableArray;
@class NSOperation;

// Holds back the events of CONNECTION while DEFERS is true (CFURLConnection.c).
__attribute__((visibility("hidden"))) void __CFURLConnectionSetDefersCallbacks(CFURLConnectionRef connection, Boolean defers);

// Hands DATA to the delegate of CONNECTION: through -connection:didReceiveData:lengthReceived: when the delegate
// implements it, else through -connection:didReceiveData:.
__attribute__((visibility("hidden"))) void __NSURLConnectionDeliverData(id delegate, NSURLConnection *connection, NSData *data);

// Whether the delegate takes data in either way.
__attribute__((visibility("hidden"))) BOOL __NSURLConnectionDelegateTakesData(id delegate);

struct InternalInit {
    NSURLConnection *connection;
    NSURLRequest *request;
    id<NSURLConnectionDataDelegate> delegate;
    NSOperationQueue *queue;
    BOOL startImmediately;
    long long _field6;
};

@protocol NSURLConnectionRequired <NSObject>

@optional

- (void)_setShouldSkipCancelOnRelease:(BOOL)shouldSkip;
- (void)_resumeLoading;
- (void)_suspendLoading;
- (void)_setDelegateQueue:(NSOperationQueue *)queue;
- (void)unscheduleFromRunLoop:(NSRunLoop *)aRunLoop forMode:(NSString *)mode;
- (void)scheduleInRunLoop:(NSRunLoop *)aRunLoop forMode:(NSString *)mode;
- (void)cancel;
- (void)start;

@end

CF_PRIVATE
@interface NSURLConnectionInternal : NSObject <NSURLConnectionRequired, NSURLAuthenticationChallengeSender> {
    NSURLConnection *_connection;
    NSOperationQueue *_delegateQueue;
    BOOL _scheduledInRunLoop;
    NSURL *_url;
    NSURLRequest *_originalRequest;
    NSURLRequest *_currentRequest;
    id<NSURLConnectionDataDelegate> _delegate;
    NSMutableDictionary *_connectionProperties;
    BOOL _connectionActive;
    CFURLConnectionRef _cfurlconnection;
    NSURLProtocol *_protocol;
    NSMutableArray *_pendingDelegateOperations;    // delegate calls waiting for the one on the delegate queue
    BOOL _delegateOperationQueued;
    id _successorDelegate;    // retained: it still gets the calls queued when the load ended
}

- (void)performDefaultHandlingForAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge;
- (void)useCredential:(NSURLCredential *)credential forAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge;
- (void)invokeForDelegate:(id<NSURLConnectionDelegate>)delegate;
- (void)_invalidate;
- (BOOL)isConnectionActive;
- (void)setConnectionActive:(BOOL)active;
- (void)_setDelegateQueue:(NSOperationQueue *)queue;
#if __BLOCKS__
- (void)_addDelegateOperation:(NSOperation *)operation;
#endif
- (NSURLRequest *)currentRequest;
- (NSURLRequest *)originalRequest;
- (NSDictionary *)_connectionProperties;
- (void)_setDefersCallbacks:(BOOL)defers;
- (void)_moveToConnection:(NSURLConnection *)connection delegate:(id<NSURLConnectionDataDelegate>)delegate;
- (void)dealloc;
- (id)initWithInfo:(const struct InternalInit *)info;

@end

@interface NSURLConnection (TakingOverLoad)
// A new connection that goes on with the load of this one and sends its messages, from the next one on, to another
// delegate (NSURLDownload takes over a load this way). Only the kinds of messages that the first delegate took are
// sent. This object has no load any more: its methods do nothing.
- (NSURLConnection *)_connectionTakingOverLoadWithDelegate:(id<NSURLConnectionDataDelegate>)delegate;
@end
