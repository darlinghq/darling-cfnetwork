//
//  NSURLSession.m
//  Foundation
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#import <Foundation/NSURLSession.h>
#import <Foundation/NSHTTPCookieStorage.h>
#import <Foundation/NSURLCache.h>
#import <Foundation/NSURLCredentialStorage.h>
#import "NSCFURLSession.h"
#import "CFNSURLConnection.h"
#import "NSHSTSStorage.h"
#import <Foundation/NSBundle.h>
#import <Foundation/NSException.h>
#import <Foundation/NSPathUtilities.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSDate.h>
#import <Foundation/NSProgress.h>

const int64_t NSURLSessionTransferSizeUnknown = -1LL;
NSString* const NSURLSessionDownloadTaskResumeData = @"NSURLSessionDownloadTaskResumeData";

const float NSURLSessionTaskPriorityDefault = 0.5;
const float NSURLSessionTaskPriorityLow = 0.25;
const float NSURLSessionTaskPriorityHigh = 0.75;

// Documented defaults of URLSessionConfiguration.
static const NSTimeInterval kDefaultRequestTimeout = 60;
static const NSTimeInterval kDefaultResourceTimeout = 7 * 24 * 60 * 60;
static const NSInteger kDefaultMaximumConnectionsPerHost = 6;

@implementation NSURLSession

@dynamic delegateQueue, delegate, configuration, sessionDescription;

+ (NSURLSession *)sharedSession
{
    static __CFOnceToken once = 0L;
    static __NSCFURLSession *sharedSession = nil;
    CF_ONCE_BEGIN(once)
        sharedSession = [[__NSCFURLSession alloc] initWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration] delegate:nil delegateQueue:nil];
        [sharedSession _markShared];
    CF_ONCE_END(once);
    return sharedSession;
}

+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
{
    return [self sessionWithConfiguration:configuration delegate:nil delegateQueue:nil];
}

+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration delegate:(id <NSURLSessionDelegate>)delegate delegateQueue:(NSOperationQueue *)queue
{
    return [[[__NSCFURLSession alloc] initWithConfiguration:configuration delegate:delegate delegateQueue:queue] autorelease];
}

// Implement the standard task-creation methods on the base class so runtime
// method lookup and swizzling on [NSURLSession class] (e.g. Firebase SDKs)
// find them even though concrete instances are subclasses such as
// __NSCFURLSession.
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
{
    return nil;
}

- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url
{
    return [self dataTaskWithRequest:[NSURLRequest requestWithURL:url]];
}

- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler
{
    return nil;
}

- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler
{
    return [self dataTaskWithRequest:[NSURLRequest requestWithURL:url] completionHandler:completionHandler];
}

- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL
{
    return nil;
}

- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData
{
    return nil;
}

- (NSURLSessionUploadTask *)uploadTaskWithStreamedRequest:(NSURLRequest *)request
{
    return nil;
}

- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler
{
    return nil;
}

- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler
{
    return nil;
}

- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request
{
    return nil;
}

- (NSURLSessionDownloadTask *)downloadTaskWithURL:(NSURL *)url
{
    return [self downloadTaskWithRequest:[NSURLRequest requestWithURL:url]];
}

- (NSURLSessionDownloadTask *)downloadTaskWithResumeData:(NSData *)resumeData
{
    return nil;
}

- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURL *location, NSURLResponse *response, NSError *error))completionHandler
{
    return nil;
}

- (NSURLSessionDownloadTask *)downloadTaskWithURL:(NSURL *)url completionHandler:(void (^)(NSURL *location, NSURLResponse *response, NSError *error))completionHandler
{
    return [self downloadTaskWithRequest:[NSURLRequest requestWithURL:url] completionHandler:completionHandler];
}

- (NSURLSessionDownloadTask *)downloadTaskWithResumeData:(NSData *)resumeData completionHandler:(void (^)(NSURL *location, NSURLResponse *response, NSError *error))completionHandler
{
    return nil;
}

@end

@implementation NSURLSessionTask

@dynamic taskIdentifier, originalRequest, currentRequest, response;
@dynamic countOfBytesReceived, countOfBytesSent, countOfBytesExpectedToSend, countOfBytesExpectedToReceive;
@dynamic taskDescription, state, error, priority, delegate;

- (int64_t)countOfBytesClientExpectsToSend
{
    return [[self _settings] countOfBytesClientExpectsToSend];
}

- (void)setCountOfBytesClientExpectsToSend:(int64_t)count
{
    [[self _settings] setCountOfBytesClientExpectsToSend:count];
}

- (int64_t)countOfBytesClientExpectsToReceive
{
    return [[self _settings] countOfBytesClientExpectsToReceive];
}

- (void)setCountOfBytesClientExpectsToReceive:(int64_t)count
{
    [[self _settings] setCountOfBytesClientExpectsToReceive:count];
}

- (NSDate *)earliestBeginDate
{
    return [[self _settings] earliestBeginDate];
}

- (void)setEarliestBeginDate:(NSDate *)date
{
    // In-process background sessions have no scheduler or launch service.
    [[self _settings] setEarliestBeginDate:date];
}

- (BOOL)prefersIncrementalDelivery
{
    return [[self _settings] prefersIncrementalDelivery];
}

- (void)setPrefersIncrementalDelivery:(BOOL)incremental
{
    // The delegate path already delivers each body chunk as it arrives.
    [[self _settings] setPrefersIncrementalDelivery:incremental];
}

- (NSProgress *)progress
{
    return [[self _settings] progressOfTask:self];
}

- (id)copyWithZone:(NSZone *)zone
{
    return [self retain];
}

@end

@implementation _NSURLSessionTaskSettings

@synthesize preconnect = _preconnect, isTopLevelNavigation = _isTopLevelNavigation;
@synthesize prefersIncrementalDelivery = _prefersIncrementalDelivery;
@synthesize countOfBytesClientExpectsToSend = _countOfBytesClientExpectsToSend;
@synthesize countOfBytesClientExpectsToReceive = _countOfBytesClientExpectsToReceive;
@synthesize earliestBeginDate = _earliestBeginDate;

- (id)init
{
    self = [super init];
    if (self != nil)
    {
        _countOfBytesClientExpectsToSend = NSURLSessionTransferSizeUnknown;
        _countOfBytesClientExpectsToReceive = NSURLSessionTransferSizeUnknown;
    }
    return self;
}

// QUIRK: the progress object has 100 units. Not documented. Evidence: macOS 10.14.4, 26.7.3 and 27.3 (tier 2): a request
// without a body is 5 of them and the response 95, in proportion to the bytes that arrived. Cancelling the object cancels the
// task and the other way round; pausing and resuming it suspend and resume the task, although it says that it is not pausable.
// Test: tests/nsurlsession-progress.m.
// GUESS: a request with a body is the larger part. macOS 27.3 reports nothing while the body is sent.
enum { kProgressUnits = 100, kSmallProgressPart = 5 };

- (NSProgress *)progressOfTask:(NSURLSessionTask *)task
{
    NSProgress *progress;
    BOOL created = NO;
    @synchronized(self)
    {
        if (_progress == nil)
        {
            created = YES;
            _progress = [[NSProgress discreteProgressWithTotalUnitCount:kProgressUnits] retain];
            _sendProgress = [[NSProgress discreteProgressWithTotalUnitCount:1] retain];
            _receiveProgress = [[NSProgress discreteProgressWithTotalUnitCount:NSURLSessionTransferSizeUnknown] retain];
            int64_t sendPart = [task countOfBytesExpectedToSend] != 0 ? kProgressUnits - kSmallProgressPart : kSmallProgressPart;
            [_progress addChild:_sendProgress withPendingUnitCount:sendPart];
            [_progress addChild:_receiveProgress withPendingUnitCount:kProgressUnits - sendPart];
            // -finishProgress: ends the cycle with the task
            [_progress setCancellationHandler:^{ [task cancel]; }];
            [_progress setPausingHandler:^{ [task suspend]; }];
            [_progress setResumingHandler:^{ [task resume]; }];
        }
        progress = [[_progress retain] autorelease];
    }
    if (created)
    {
        [self updateProgressOfTask:task];
        if ([task state] == NSURLSessionTaskStateCompleted)
            [self finishProgress:[task error] == nil];
    }
    return progress;
}

- (void)updateProgressOfTask:(NSURLSessionTask *)task
{
    NSProgress *send, *receive;
    @synchronized(self)
    {
        send = [[_sendProgress retain] autorelease];
        receive = [[_receiveProgress retain] autorelease];
    }
    if (send == nil)
        return;
    int64_t toSend = [task countOfBytesExpectedToSend];
    if (toSend != 0)
    {
        [send setTotalUnitCount:toSend];
        [send setCompletedUnitCount:[task countOfBytesSent]];
    }
    if ([task response] == nil)
        return;
    if (toSend == 0)
        [send setCompletedUnitCount:1];
    int64_t toReceive = [task countOfBytesExpectedToReceive];
    if (toReceive > 0)
        [receive setTotalUnitCount:toReceive];
    [receive setCompletedUnitCount:[task countOfBytesReceived]];
}

- (void)finishProgress:(BOOL)complete
{
    NSProgress *progress;
    @synchronized(self)
    {
        progress = [[_progress retain] autorelease];
        if (complete && progress != nil)
        {
            NSProgress *parts[] = { _sendProgress, _receiveProgress };
            for (int i = 0; i < 2; i++)
            {
                int64_t units = MAX([parts[i] completedUnitCount], 1);
                [parts[i] setTotalUnitCount:units];
                [parts[i] setCompletedUnitCount:units];
            }
        }
    }
    [progress setCancellationHandler:nil];
    [progress setPausingHandler:nil];
    [progress setResumingHandler:nil];
}

- (void)cancelProgress
{
    NSProgress *progress;
    @synchronized(self)
    {
        progress = [[_progress retain] autorelease];
    }
    [progress cancel];
}

@synthesize siteForCookies = _siteForCookies, storagePartitionIdentifier = _storagePartitionIdentifier;
@synthesize bytesPerSecondLimit = _bytesPerSecondLimit, pathToDownloadTaskFile = _pathToDownloadTaskFile;
@synthesize hostOverride = _hostOverride, explicitCookieStorage = _explicitCookieStorage;
@synthesize effectiveConfiguration = _effectiveConfiguration;
@synthesize cookieTransformCallback = _cookieTransformCallback;

- (void)dealloc
{
    [_siteForCookies release];
    [_storagePartitionIdentifier release];
    [_pathToDownloadTaskFile release];
    [_hostOverride release];
    [_explicitCookieStorage release];
    [_effectiveConfiguration release];
    [_cookieTransformCallback release];
    [_earliestBeginDate release];
    [_progress release];
    [_sendProgress release];
    [_receiveProgress release];
    [super dealloc];
}

@end

// Private settings of a task that WebKit and other system frameworks use; their
// defaults (NO, nil and 0) are what macOS 26.7.3 gives for a new data task. Test:
// nsurlsessiontask-private-settings. Darling's loader acts on _preconnect,
// _bytesPerSecondLimit and the adopted configuration; the others are kept for
// callers to read back.
@implementation NSURLSessionTask (NSURLSessionTaskPrivate)

- (_NSURLSessionTaskSettings *)_settings
{
    return nil;
}

- (BOOL)_preconnect { return [[self _settings] preconnect]; }
- (void)set_preconnect:(BOOL)value { [[self _settings] setPreconnect:value]; }
- (BOOL)_isTopLevelNavigation { return [[self _settings] isTopLevelNavigation]; }
- (void)set_isTopLevelNavigation:(BOOL)value { [[self _settings] setIsTopLevelNavigation:value]; }
- (NSURL *)_siteForCookies { return [[self _settings] siteForCookies]; }
- (void)set_siteForCookies:(NSURL *)value { [[self _settings] setSiteForCookies:value]; }
- (NSString *)_storagePartitionIdentifier { return [[self _settings] storagePartitionIdentifier]; }
- (void)set_storagePartitionIdentifier:(NSString *)value { [[self _settings] setStoragePartitionIdentifier:value]; }
- (int64_t)_bytesPerSecondLimit { return [[self _settings] bytesPerSecondLimit]; }
- (void)set_bytesPerSecondLimit:(int64_t)value { [[self _settings] setBytesPerSecondLimit:value]; }
- (NSString *)_pathToDownloadTaskFile { return [[self _settings] pathToDownloadTaskFile]; }
- (void)set_pathToDownloadTaskFile:(NSString *)value { [[self _settings] setPathToDownloadTaskFile:value]; }

// A block that may change the cookies a response sets before they are stored. Darling's
// sessions store the cookies of responses without calling it.
- (NSArray *(^)(NSArray *))_cookieTransformCallback { return [[self _settings] cookieTransformCallback]; }
- (void)set_cookieTransformCallback:(NSArray *(^)(NSArray *))value { [[self _settings] setCookieTransformCallback:value]; }

// A Network framework endpoint (nw_endpoint_t) to connect to instead of the URL's host.
- (id)_hostOverride { return [[self _settings] hostOverride]; }
- (void)set_hostOverride:(id)value { [[self _settings] setHostOverride:value]; }

- (void)_setExplicitCookieStorage:(CFTypeRef)storage
{
    [[self _settings] setExplicitCookieStorage:(id)storage];
}

// The task uses this configuration in place of its session's.
- (void)_adoptEffectiveConfiguration:(NSURLSessionConfiguration *)configuration
{
    [[self _settings] setEffectiveConfiguration:configuration];
}

// Content-coded bytes of the response body. macOS reports 0 for a response
// without a Content-Encoding, and Darling doesn't count them otherwise yet.
- (int64_t)_countOfBytesReceivedEncoded
{
    return 0;
}

- (NSArray *)_resolvedCNAMEChain
{
    return nil;
}

// The task's metrics so far; there are metrics before the task has started.
- (NSURLSessionTaskMetrics *)_incompleteTaskMetrics
{
    NSDate *now = [NSDate date];
    NSDateInterval *interval = [[[NSDateInterval alloc] initWithStartDate:now endDate:now] autorelease];
    return [[[NSURLSessionTaskMetrics alloc] _initWithTaskInterval:interval redirectCount:0] autorelease];
}

@end

@implementation NSURLSessionDataTask
@end

@implementation NSURLSessionWebSocketMessage

- (instancetype)initWithData:(NSData *)data
{
    if ((self = [super init])) {
        _type = NSURLSessionWebSocketMessageTypeData;
        _data = [data copy];
    }
    return self;
}

- (instancetype)initWithString:(NSString *)string
{
    if ((self = [super init])) {
        _type = NSURLSessionWebSocketMessageTypeString;
        _string = [string copy];
    }
    return self;
}

- (void)dealloc
{
    [_data release];
    [_string release];
    [super dealloc];
}

- (NSURLSessionWebSocketMessageType)type
{
    return _type;
}

// A message holds either data or a string; the other accessor returns nil.
- (NSData *)data
{
    return _data;
}

- (NSString *)string
{
    return _string;
}

@end


// Darling's sessions do not measure their transactions yet, so every value is
// one that was not measured: nil, 0, NO or the Unknown case.
@implementation NSURLSessionTaskTransactionMetrics

- (NSURLRequest *)request { return nil; }
- (NSURLResponse *)response { return nil; }
- (NSDate *)fetchStartDate { return nil; }
- (NSDate *)domainLookupStartDate { return nil; }
- (NSDate *)domainLookupEndDate { return nil; }
- (NSDate *)connectStartDate { return nil; }
- (NSDate *)secureConnectionStartDate { return nil; }
- (NSDate *)secureConnectionEndDate { return nil; }
- (NSDate *)connectEndDate { return nil; }
- (NSDate *)requestStartDate { return nil; }
- (NSDate *)requestEndDate { return nil; }
- (NSDate *)responseStartDate { return nil; }
- (NSDate *)responseEndDate { return nil; }
- (NSString *)networkProtocolName { return nil; }
- (NSString *)localAddress { return nil; }
- (NSNumber *)localPort { return nil; }
- (NSString *)remoteAddress { return nil; }
- (NSNumber *)remotePort { return nil; }
- (NSNumber *)negotiatedTLSProtocolVersion { return nil; }
- (NSNumber *)negotiatedTLSCipherSuite { return nil; }
- (int64_t)countOfRequestHeaderBytesSent { return 0; }
- (int64_t)countOfRequestBodyBytesSent { return 0; }
- (int64_t)countOfRequestBodyBytesBeforeEncoding { return 0; }
- (int64_t)countOfResponseHeaderBytesReceived { return 0; }
- (int64_t)countOfResponseBodyBytesReceived { return 0; }
- (int64_t)countOfResponseBodyBytesAfterDecoding { return 0; }
- (BOOL)isProxyConnection { return NO; }
- (BOOL)isReusedConnection { return NO; }
- (BOOL)isCellular { return NO; }
- (BOOL)isExpensive { return NO; }
- (BOOL)isConstrained { return NO; }
- (BOOL)isMultipath { return NO; }
- (NSURLSessionTaskMetricsResourceFetchType)resourceFetchType { return NSURLSessionTaskMetricsResourceFetchTypeUnknown; }
- (NSURLSessionTaskMetricsDomainResolutionProtocol)domainResolutionProtocol { return NSURLSessionTaskMetricsDomainResolutionProtocolUnknown; }

@end

@implementation NSURLSessionStreamTask
@end

@implementation NSURLSessionWebSocketTask
@end

@implementation NSURLSessionDownloadTask
@end

@implementation NSURLSessionUploadTask
@end

@implementation NSURLSessionConfiguration

@dynamic identifier, requestCachePolicy, timeoutIntervalForRequest, timeoutIntervalForResource;
@dynamic networkServiceType, allowsCellularAccess, discretionary, sessionSendsLaunchEvents;
@dynamic connectionProxyDictionary, TLSMinimumSupportedProtocol, TLSMaximumSupportedProtocol;
@dynamic HTTPShouldUsePipelining, HTTPShouldSetCookies, HTTPCookieAcceptPolicy, HTTPAdditionalHeaders;
@dynamic HTTPMaximumConnectionsPerHost, HTTPCookieStorage, URLCredentialStorage, URLCache, protocolClasses;
@dynamic waitsForConnectivity, allowsExpensiveNetworkAccess, allowsConstrainedNetworkAccess, requiresDNSSECValidation;
@dynamic multipathServiceType, shouldUseExtendedBackgroundIdleMode, sharedContainerIdentifier;
@dynamic TLSMinimumSupportedProtocolVersion, TLSMaximumSupportedProtocolVersion;
@dynamic allowsUltraConstrainedNetworkAccess, enablesEarlyData, usesClassicLoadingMode;

+ (NSURLSessionConfiguration *)defaultSessionConfiguration
{
    __NSCFURLSessionConfiguration *configuration = [[__NSCFURLSessionConfiguration alloc] init];
    [configuration setURLCredentialStorage:[NSURLCredentialStorage sharedCredentialStorage]];
    [configuration setHTTPCookieStorage:[NSHTTPCookieStorage sharedHTTPCookieStorage]];
    [configuration setURLCache:[NSURLCache sharedURLCache]];
    configuration->_hstsStorage = [[_NSHSTSStorage alloc] initPersistentStoreWithURL:[self _defaultHSTSStorageURL]];
    return [configuration autorelease];
}

// No persistent cookie, credential or cache store. The in-memory ones Apple provides are
// left out as well, so its sessions load every response from the server.
+ (NSURLSessionConfiguration *)ephemeralSessionConfiguration
{
    __NSCFURLSessionConfiguration *configuration = [[__NSCFURLSessionConfiguration alloc] init];
    configuration->_ephemeral = YES;
    configuration->_hstsStorage = [[_NSHSTSStorage alloc] initInMemoryStore];
    return [configuration autorelease];
}

// A background configuration is a default one with an identifier, and, as documented, it sends launch
// events by default. There is no transfer daemon: its sessions transfer in the process, while it runs.
+ (NSURLSessionConfiguration *)backgroundSessionConfigurationWithIdentifier:(NSString *)identifier
{
    __NSCFURLSessionConfiguration *configuration = (__NSCFURLSessionConfiguration *)[self defaultSessionConfiguration];
    [configuration _becomeBackgroundConfigurationWithIdentifier:identifier];
    return configuration;
}

// The name before macOS 10.10, deprecated since.
+ (NSURLSessionConfiguration *)backgroundSessionConfiguration:(NSString *)identifier
{
    return [self backgroundSessionConfigurationWithIdentifier:identifier];
}

// ~/Library/HTTPStorages/<bundle identifier or process name>, beside the cookies of the process.
+ (NSURL *)_defaultHSTSStorageURL
{
    NSString *name = [[NSBundle mainBundle] bundleIdentifier];
    if ([name length] == 0)
        name = [[NSProcessInfo processInfo] processName];
    NSString *path = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/HTTPStorages"] stringByAppendingPathComponent:name];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

@end

static uint16_t versionOfSSLProtocol(SSLProtocol protocol)
{
    switch (protocol)
    {
        case kSSLProtocolUnknown:
        case kSSLProtocolAll:
            return _NSURLSessionTLSUnset;
        case kSSLProtocol2:
        case kSSLProtocol3:
            return 0x0300; // older than every TLS version
        case kTLSProtocol1:
            return 0x0301;
        case kTLSProtocol11:
            return 0x0302;
        case kTLSProtocol12:
            return 0x0303;
        case kTLSProtocol13:
        case kTLSProtocolMaxSupported:
            return 0x0304;
        default:
            return _NSURLSessionTLSUnsupported;
    }
}

@implementation __NSCFURLSessionConfiguration

- (void)_becomeBackgroundConfigurationWithIdentifier:(NSString *)identifier
{
    identifier = [identifier copy];
    [_identifier release];
    _identifier = identifier;
    _sessionSendsLaunchEvents = YES;
}

@synthesize identifier = _identifier;
@synthesize requestCachePolicy = _requestCachePolicy;
@synthesize timeoutIntervalForRequest = _timeoutIntervalForRequest;
@synthesize timeoutIntervalForResource = _timeoutIntervalForResource;
@synthesize networkServiceType = _networkServiceType;
@synthesize allowsCellularAccess = _allowsCellularAccess;
@synthesize discretionary = _discretionary;
@synthesize sessionSendsLaunchEvents = _sessionSendsLaunchEvents;
@synthesize connectionProxyDictionary = _connectionProxyDictionary;
@synthesize TLSMinimumSupportedProtocol = _TLSMinimumSupportedProtocol;
@synthesize TLSMaximumSupportedProtocol = _TLSMaximumSupportedProtocol;
@synthesize HTTPShouldUsePipelining = _HTTPShouldUsePipelining;
@synthesize HTTPShouldSetCookies = _HTTPShouldSetCookies;
@synthesize HTTPCookieAcceptPolicy = _HTTPCookieAcceptPolicy;
@synthesize HTTPAdditionalHeaders = _HTTPAdditionalHeaders;
@synthesize HTTPMaximumConnectionsPerHost = _HTTPMaximumConnectionsPerHost;
@synthesize HTTPCookieStorage = _HTTPCookieStorage;
@synthesize URLCredentialStorage = _URLCredentialStorage;
@synthesize URLCache = _URLCache;
@synthesize protocolClasses = _protocolClasses;
// Recorded for the app to read back; the libcurl transport does not act on them (it does not
// wait for connectivity, and every network counts as unconstrained and inexpensive).
@synthesize waitsForConnectivity = _waitsForConnectivity;
@synthesize allowsExpensiveNetworkAccess = _allowsExpensiveNetworkAccess;
@synthesize allowsConstrainedNetworkAccess = _allowsConstrainedNetworkAccess;
// Kept only: the resolver cannot tell whether an answer was validated, and the requests are sent as without it.
@synthesize requiresDNSSECValidation = _requiresDNSSECValidation;
// The transport does not recognize ultra-constrained interfaces, negotiate
// early data, or provide an alternate classic loader.
@synthesize allowsUltraConstrainedNetworkAccess = _allowsUltraConstrainedNetworkAccess;
@synthesize enablesEarlyData = _enablesEarlyData;
@synthesize usesClassicLoadingMode = _usesClassicLoadingMode;
@synthesize multipathServiceType = _multipathServiceType;
@synthesize shouldUseExtendedBackgroundIdleMode = _shouldUseExtendedBackgroundIdleMode;
@synthesize sharedContainerIdentifier = _sharedContainerIdentifier;
@synthesize TLSMinimumSupportedProtocolVersion = _TLSMinimumSupportedProtocolVersion;
@synthesize TLSMaximumSupportedProtocolVersion = _TLSMaximumSupportedProtocolVersion;

// The ivars are zero until the application sets a version: the transport tells
// a version it was given from the documented default, which it does not apply.
- (tls_protocol_version_t)TLSMinimumSupportedProtocolVersion
{
    return _TLSMinimumSupportedProtocolVersion != 0 ? _TLSMinimumSupportedProtocolVersion : 0x0303; // tls_protocol_version_TLSv12
}

- (tls_protocol_version_t)TLSMaximumSupportedProtocolVersion
{
    return _TLSMaximumSupportedProtocolVersion != 0 ? _TLSMaximumSupportedProtocolVersion : 0x0304; // tls_protocol_version_TLSv13
}

// Inside the class, for its ivars.
_NSURLSessionTLSVersions _NSURLSessionTLSVersionsOfConfiguration(NSURLSessionConfiguration *configuration)
{
    __NSCFURLSessionConfiguration *own = (__NSCFURLSessionConfiguration *)configuration;
    return (_NSURLSessionTLSVersions){
        .minimum = own->_TLSMinimumSupportedProtocolVersion,
        .legacyMinimum = versionOfSSLProtocol(own->_TLSMinimumSupportedProtocol),
        .maximum = own->_TLSMaximumSupportedProtocolVersion,
        .legacyMaximum = versionOfSSLProtocol(own->_TLSMaximumSupportedProtocol),
    };
}

- (id)init
{
    self = [super init];
    if (self)
    {
        _requestCachePolicy = NSURLRequestUseProtocolCachePolicy;
        _timeoutIntervalForRequest = kDefaultRequestTimeout;
        _timeoutIntervalForResource = kDefaultResourceTimeout;
        _networkServiceType = NSURLNetworkServiceTypeDefault;
        _allowsCellularAccess = YES;
        _HTTPShouldSetCookies = YES;
        _HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyOnlyFromMainDocumentDomain;
        _HTTPMaximumConnectionsPerHost = kDefaultMaximumConnectionsPerHost;
        _allowsExpensiveNetworkAccess = YES;
        _allowsConstrainedNetworkAccess = YES;
        // as on macOS 26.7.3 (test: tests/nsurlsessionconfiguration-spi.m)
        _connectionCacheNumPriorityLevels = 4;
        _connectionCacheMinimumFastLanePriority = 1;
    }
    return self;
}

- (void)dealloc
{
    [_identifier release];
    [_connectionProxyDictionary release];
    [_HTTPAdditionalHeaders release];
    [_HTTPCookieStorage release];
    [_URLCredentialStorage release];
    [_URLCache release];
    [_protocolClasses release];
    [_sharedContainerIdentifier release];
    [_hstsStorage release];
    [_sourceApplicationAuditTokenData release];
    [_sourceApplicationBundleIdentifier release];
    [_sourceApplicationSecondaryIdentifier release];
    [_attributedBundleIdentifier release];
    [_suppressedAutoAddedHTTPHeaders release];
    [_socketStreamProperties release];
    [_appleIDContext release];
    [super dealloc];
}

- (id)copyWithZone:(NSZone *)zone
{
    __NSCFURLSessionConfiguration *copy = [[__NSCFURLSessionConfiguration allocWithZone:zone] init];
    copy->_identifier = [_identifier copy];
    copy->_requestCachePolicy = _requestCachePolicy;
    copy->_timeoutIntervalForRequest = _timeoutIntervalForRequest;
    copy->_timeoutIntervalForResource = _timeoutIntervalForResource;
    copy->_networkServiceType = _networkServiceType;
    copy->_allowsCellularAccess = _allowsCellularAccess;
    copy->_discretionary = _discretionary;
    copy->_sessionSendsLaunchEvents = _sessionSendsLaunchEvents;
    copy->_connectionProxyDictionary = [_connectionProxyDictionary copy];
    copy->_TLSMinimumSupportedProtocol = _TLSMinimumSupportedProtocol;
    copy->_TLSMaximumSupportedProtocol = _TLSMaximumSupportedProtocol;
    copy->_HTTPShouldUsePipelining = _HTTPShouldUsePipelining;
    copy->_HTTPShouldSetCookies = _HTTPShouldSetCookies;
    copy->_HTTPCookieAcceptPolicy = _HTTPCookieAcceptPolicy;
    copy->_HTTPAdditionalHeaders = [_HTTPAdditionalHeaders copy];
    copy->_HTTPMaximumConnectionsPerHost = _HTTPMaximumConnectionsPerHost;
    copy->_HTTPCookieStorage = [_HTTPCookieStorage retain];
    copy->_URLCredentialStorage = [_URLCredentialStorage retain];
    copy->_URLCache = [_URLCache retain];
    copy->_protocolClasses = [_protocolClasses copy];
    copy->_waitsForConnectivity = _waitsForConnectivity;
    copy->_allowsExpensiveNetworkAccess = _allowsExpensiveNetworkAccess;
    copy->_allowsConstrainedNetworkAccess = _allowsConstrainedNetworkAccess;
    copy->_requiresDNSSECValidation = _requiresDNSSECValidation;
    copy->_allowsUltraConstrainedNetworkAccess = _allowsUltraConstrainedNetworkAccess;
    copy->_enablesEarlyData = _enablesEarlyData;
    copy->_usesClassicLoadingMode = _usesClassicLoadingMode;
    copy->_multipathServiceType = _multipathServiceType;
    copy->_shouldUseExtendedBackgroundIdleMode = _shouldUseExtendedBackgroundIdleMode;
    copy->_sharedContainerIdentifier = [_sharedContainerIdentifier copy];
    copy->_TLSMinimumSupportedProtocolVersion = _TLSMinimumSupportedProtocolVersion;
    copy->_TLSMaximumSupportedProtocolVersion = _TLSMaximumSupportedProtocolVersion;
    copy->_hstsStorage = [_hstsStorage retain];
    copy->_ephemeral = _ephemeral;
    copy->_timingDataOptions = _timingDataOptions;
    copy->_sourceApplicationAuditTokenData = [_sourceApplicationAuditTokenData copy];
    copy->_sourceApplicationBundleIdentifier = [_sourceApplicationBundleIdentifier copy];
    copy->_sourceApplicationSecondaryIdentifier = [_sourceApplicationSecondaryIdentifier copy];
    copy->_attributedBundleIdentifier = [_attributedBundleIdentifier copy];
    copy->_suppressedAutoAddedHTTPHeaders = [_suppressedAutoAddedHTTPHeaders copy];
    copy->_socketStreamProperties = [_socketStreamProperties copy];
    copy->_connectionCacheNumPriorityLevels = _connectionCacheNumPriorityLevels;
    copy->_connectionCacheNumFastLanes = _connectionCacheNumFastLanes;
    copy->_connectionCacheMinimumFastLanePriority = _connectionCacheMinimumFastLanePriority;
    copy->_shouldSkipPreferredClientCertificateLookup = _shouldSkipPreferredClientCertificateLookup;
    copy->_preventsSystemHTTPProxyAuthentication = _preventsSystemHTTPProxyAuthentication;
    copy->_requiresSecureHTTPSProxyConnection = _requiresSecureHTTPSProxyConnection;
    copy->_usesNWLoader = _usesNWLoader;
    copy->_allowsHSTSWithUntrustedRootCertificate = _allowsHSTSWithUntrustedRootCertificate;
    copy->_appleIDContext = [_appleIDContext copy];
    // QUIRK: a copy doesn't keep _skipsStackTraceCapture. Not documented. Evidence:
    // black-box observation on macOS 26.7.3 (tier 2). Test: tests/nsurlsessionconfiguration-spi.m,
    // "quirk: copy drops _skipsStackTraceCapture".
    return copy;
}

#pragma mark - SPI

// The properties below are SPI that WebKit sets on its sessions. Darling's loader does not act
// on them; they are kept, and copied with the configuration, as observed on macOS 26.7.3.

#define SPI_SCALAR(type, name, setter) \
    - (type)name { return name; } \
    - (void)setter:(type)value { name = value; }
#define SPI_COPY(type, name, setter) \
    - (type)name { return name; } \
    - (void)setter:(type)value { if (value == name) return; [name release]; name = [value copy]; }

SPI_SCALAR(int64_t, _timingDataOptions, set_timingDataOptions)
SPI_SCALAR(NSInteger, _connectionCacheNumPriorityLevels, set_connectionCacheNumPriorityLevels)
SPI_SCALAR(NSInteger, _connectionCacheNumFastLanes, set_connectionCacheNumFastLanes)
SPI_SCALAR(NSInteger, _connectionCacheMinimumFastLanePriority, set_connectionCacheMinimumFastLanePriority)
SPI_SCALAR(BOOL, _shouldSkipPreferredClientCertificateLookup, set_shouldSkipPreferredClientCertificateLookup)
SPI_SCALAR(BOOL, _preventsSystemHTTPProxyAuthentication, set_preventsSystemHTTPProxyAuthentication)
SPI_SCALAR(BOOL, _requiresSecureHTTPSProxyConnection, set_requiresSecureHTTPSProxyConnection)
SPI_SCALAR(BOOL, _usesNWLoader, set_usesNWLoader)
SPI_SCALAR(BOOL, _allowsHSTSWithUntrustedRootCertificate, set_allowsHSTSWithUntrustedRootCertificate)
SPI_SCALAR(BOOL, _skipsStackTraceCapture, set_skipsStackTraceCapture)
SPI_COPY(NSString *, _sourceApplicationBundleIdentifier, set_sourceApplicationBundleIdentifier)
SPI_COPY(NSString *, _sourceApplicationSecondaryIdentifier, set_sourceApplicationSecondaryIdentifier)
SPI_COPY(NSString *, _attributedBundleIdentifier, set_attributedBundleIdentifier)
SPI_COPY(NSSet *, _suppressedAutoAddedHTTPHeaders, set_suppressedAutoAddedHTTPHeaders)
SPI_COPY(NSDictionary *, _socketStreamProperties, set_socketStreamProperties)
// Unlike the others, the loader acts on this one (see "Apple ID context" in NSCFURLSession.m).
SPI_COPY(id, _appleIDContext, set_appleIDContext)

#undef SPI_SCALAR
#undef SPI_COPY

- (NSData *)_sourceApplicationAuditTokenData
{
    return _sourceApplicationAuditTokenData;
}

// QUIRK: only an audit token's worth of data (32 bytes, the size of audit_token_t) is kept;
// data of any other length clears the property. Not documented. Evidence: black-box observation
// on macOS 26.7.3 (tier 2). Test: tests/nsurlsessionconfiguration-spi.m, "quirk: audit token
// data of another length is dropped".
- (void)set_sourceApplicationAuditTokenData:(NSData *)data
{
    NSData *kept = [data length] == 32 ? [data copy] : nil;
    [_sourceApplicationAuditTokenData release];
    _sourceApplicationAuditTokenData = kept;
}

- (_NSHSTSStorage *)_hstsStorage
{
    return _hstsStorage;
}

// QUIRK: an ephemeral configuration refuses a store kept on disk, raising
// NSInvalidArgumentException. Not documented. Evidence: black-box observation on macOS 26.7.3
// (tier 2), with the reason "Ephemeral sessions must use ephemeral HSTS storage.".
// Test: tests/nshstsstorage.m, "quirk: ephemeral configuration refuses a persistent store".
- (void)set_hstsStorage:(_NSHSTSStorage *)storage
{
    if (_ephemeral && [storage _isPersistent])
        [NSException raise:NSInvalidArgumentException format:@"Ephemeral sessions must use ephemeral HSTS storage."];
    [storage retain];
    [_hstsStorage release];
    _hstsStorage = storage;
}

@end
