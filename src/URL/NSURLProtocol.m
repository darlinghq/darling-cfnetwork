//
//  NSURLProtocol.m
//  Foundation
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#import <Foundation/NSURLProtocol.h>
#import "NSURLProtocolInternal.h"
#import "NSURLConnectionInternal.h"
#import <Foundation/NSObjectInternal.h>
#import <Foundation/NSURLRequest.h>
#if __BLOCKS__
#import <Foundation/NSURLSession.h>
#endif
#import "NSURLRequestInternal.h"
#import <CFNetwork/CFURLRequest.h>
#import <objc/runtime.h>
#import <Foundation/NSURL.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSLegacyIvarAccess.h>

static NSMutableArray *sRegisteredClasses = nil;

@implementation NSURLProtocolDefaultClient

- (void)URLProtocol:(NSURLProtocol *)protocol wasRedirectedToRequest:(NSURLRequest *)request redirectResponse:(NSURLResponse *)redirectResponse
{
    [self.delegate connection:self.connection willSendRequest:request redirectResponse:redirectResponse];
}

- (void)URLProtocol:(NSURLProtocol *)protocol cachedResponseIsValid:(NSCachedURLResponse *)cachedResponse
{
    [self.delegate connection:self.connection willCacheResponse:cachedResponse];
}

- (void)URLProtocol:(NSURLProtocol *)protocol didReceiveResponse:(NSURLResponse *)response cacheStoragePolicy:(NSURLCacheStoragePolicy)policy
{
    [self.delegate connection:self.connection didReceiveResponse:response];
}

- (void)URLProtocol:(NSURLProtocol *)protocol didLoadData:(NSData *)data
{
    __NSURLConnectionDeliverData(self.delegate, self.connection, data);
}

- (void)URLProtocolDidFinishLoading:(NSURLProtocol *)protocol
{
    [self.delegate connectionDidFinishLoading:self.connection];
}

- (void)URLProtocol:(NSURLProtocol *)protocol didFailWithError:(NSError *)error
{
    [self.delegate connection:self.connection didFailWithError:error];
}

- (void)URLProtocol:(NSURLProtocol *)protocol didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
{
    [self.delegate connection:self.connection didReceiveAuthenticationChallenge:challenge];
}

- (void)URLProtocol:(NSURLProtocol *)protocol didCancelAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
{
    [self.delegate connection:self.connection didCancelAuthenticationChallenge:challenge];
}

- (void)dealloc
{
    self.delegate = nil;
    self.connection = nil;
    [super dealloc];
}

@end

@implementation NSURLProtocol

+ (void)initialize
{
    @synchronized(self)
    {
        if (sRegisteredClasses == nil) {
            sRegisteredClasses = [[NSMutableArray alloc] init];
        }
    }
}

+ (NSArray *)_registeredClasses
{
    @synchronized(self)
    {
        return [[sRegisteredClasses copy] autorelease];
    }
}


+ (Class)_protocolClassForRequest:(NSURLRequest *)request
{
    for (Class protocolClass in [self _registeredClasses])
    {
        if ([protocolClass canInitWithRequest:request])
        {
            return protocolClass;
        }
    }
    return Nil;
}

// The variant WebKit uses: skipAppSSO leaves out the protocols of app single sign-on extensions, which Darling
// does not have, so the class is the one -_protocolClassForRequest: finds.
+ (Class)_protocolClassForRequest:(NSURLRequest *)request skipAppSSO:(BOOL)skipAppSSO
{
    return [self _protocolClassForRequest:request];
}


+ (BOOL)canInitWithRequest:(NSURLRequest *)request
{
    return YES; //also part of workaround. Should be replaced with NSRequestConcreteImplementation();
}

#if __BLOCKS__
+ (BOOL)canInitWithTask:(NSURLSessionTask *)task
{
    NSURLRequest *request = [task currentRequest];
    return request != nil && [self canInitWithRequest:request];
}

- (instancetype)initWithTask:(NSURLSessionTask *)task cachedResponse:(NSCachedURLResponse *)cachedResponse client:(id <NSURLProtocolClient>)client
{
    self = [self initWithRequest:[task currentRequest] cachedResponse:cachedResponse client:client];
    if (self != nil)
        NS_EXTRA(NSURLProtocol, self)->_task = [task retain];
    return self;
}

- (NSURLSessionTask *)task
{
    return NS_EXTRA(NSURLProtocol, self)->_task;
}
#endif

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request
{
    NSRequestConcreteImplementation();
    return nil;
}

+ (BOOL)requestIsCacheEquivalent:(NSURLRequest *)a toRequest:(NSURLRequest *)b
{
    BOOL ok = YES;
    if (self == [NSURLProtocol class])
    {
        ok = ![[a URL] isEqual:[b URL]];
    }
    return [self canInitWithRequest:a] && [self canInitWithRequest:b] && ok;
}

// The properties belong to the request's CFURLRequest, so that they are
// copied with the request and that CFNetwork's own callers see them too.
+ (id)propertyForKey:(NSString *)key inRequest:(NSURLRequest *)request
{
    return [(id)_CFURLRequestCopyProtocolPropertyForKey([request _CFURLRequest], (CFStringRef)key) autorelease];
}

+ (void)setProperty:(id)value forKey:(NSString *)key inRequest:(NSMutableURLRequest *)request
{
    _CFURLRequestSetProtocolProperty([request _CFURLRequest], (CFStringRef)key, (CFTypeRef)value);
}

+ (void)removePropertyForKey:(NSString *)key inRequest:(NSMutableURLRequest *)request
{
    _CFURLRequestSetProtocolProperty([request _CFURLRequest], (CFStringRef)key, NULL);
}

+ (BOOL)registerClass:(Class)protocolClass
{
    if (![protocolClass isSubclassOfClass:self])
    {
        return NO;
    }
    @synchronized(self)
    {
        [sRegisteredClasses removeObject:protocolClass];
        [sRegisteredClasses insertObject:protocolClass atIndex:0];
    }
    return YES;
}

+ (void)unregisterClass:(Class)protocolClass
{
    @synchronized(self)
    {
        [sRegisteredClasses removeObject:protocolClass];
    }
}

- (id)initWithRequest:(NSURLRequest *)request cachedResponse:(NSCachedURLResponse *)cachedResponse client:(id <NSURLProtocolClient>)client
{
    self = [super init];
    if (self != nil)
    {
        NS_EXTRA(NSURLProtocol, self)->_request = [request retain];
        NS_EXTRA(NSURLProtocol, self)->_cachedResponse = [cachedResponse retain];
        NS_EXTRA(NSURLProtocol, self)->_client = [client retain];
    }
    return self;
}

- (void)dealloc
{
    [NS_EXTRA(NSURLProtocol, self)->_task release];
    [NS_EXTRA(NSURLProtocol, self)->_client release];
    [NS_EXTRA(NSURLProtocol, self)->_cachedResponse release];
    [NS_EXTRA(NSURLProtocol, self)->_request release];
    NS_EXTRA_FREE(NSURLProtocol, self);
    [super dealloc];
}

- (id <NSURLProtocolClient>)client
{
    return NS_EXTRA(NSURLProtocol, self)->_client;
}

- (NSURLRequest *)request
{
    return NS_EXTRA(NSURLProtocol, self)->_request;
}

- (NSCachedURLResponse *)cachedResponse
{
    return NS_EXTRA(NSURLProtocol, self)->_cachedResponse;
}

- (void)startLoading
{
    NSRequestConcreteImplementation();
}

- (void)stopLoading
{
    NSRequestConcreteImplementation();
}


@end
