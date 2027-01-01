#ifndef __CFURLREQUEST__
#define __CFURLREQUEST__

#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFURL.h>
#include <CoreFoundation/CFStream.h>
#include <CoreFoundation/CFArray.h>
#include <CFNetwork/CFHTTPMessage.h>
#include <stdlib.h>

#if PRAGMA_ONCE
#pragma once
#endif

typedef CF_ENUM(UInt32, CFURLRequestCachePolicy) {
    CFURLRequestUseProtocolCachePolicy                = 0,
    CFURLRequestReloadIgnoringLocalCacheData          = 1,
    CFURLRequestReloadIgnoringLocalAndRemoteCacheData = 4,
    CFURLRequestReloadIgnoringCacheData               = CFURLRequestReloadIgnoringLocalCacheData,
    CFURLRequestReturnCacheDataElseLoad               = 2,
    CFURLRequestReturnCacheDataDontLoad               = 3,
    CFURLRequestReloadRevalidatingCacheData           = 5,
};

typedef CF_ENUM(UInt32, CFURLRequestNetworkServiceType) {
    CFURLNetworkServiceTypeDefault    = 0,
    CFURLNetworkServiceTypeVoIP       = 1,
    CFURLNetworkServiceTypeVideo      = 2,
    CFURLNetworkServiceTypeBackground = 3,
    CFURLNetworkServiceTypeVoice      = 4
};

// The request's attribution: whether it comes from the user or from an app.
// Foundation gives and takes it as NSURLRequestAttribution.
typedef CF_ENUM(UInt32, CFURLRequestAttribution) {
    CFURLRequestAttributionDeveloper = 0,
    CFURLRequestAttributionUser      = 1
};

__BEGIN_DECLS

typedef const struct _CFURLRequest *CFURLRequestRef;
typedef struct _CFURLRequest *CFMutableURLRequestRef;

CFStringRef CFURLRequestCopyDebugDescription(CFURLRequestRef req);
void __CFURLRequestLog(CFURLRequestRef req);
extern int __CFURLRequestLogging;

CFURLRequestRef CFURLRequestCreate(CFAllocatorRef allocator, CFURLRef url, CFURLRequestCachePolicy policy, CFTimeInterval timeout);
CFURLRequestRef CFURLRequestCreateCopy(CFAllocatorRef allocator, CFURLRequestRef request);
CFURLRef CFURLRequestGetURL(CFURLRequestRef request);
CFURLRequestCachePolicy CFURLRequestGetCachePolicy(CFURLRequestRef request);
CFTimeInterval CFURLRequestGetTimeout(CFURLRequestRef request);
CFURLRef CFURLRequestCopyMainDocumentURL(CFURLRequestRef request);
CFURLRequestNetworkServiceType CFURLRequestGetServiceType(CFURLRequestRef request);
Boolean CFURLRequestAllowsCellularAccess(CFURLRequestRef request);
Boolean CFURLRequestAllowsExpensiveNetworkAccess(CFURLRequestRef request);
Boolean CFURLRequestAllowsConstrainedNetworkAccess(CFURLRequestRef request);
__attribute__((visibility("hidden"))) Boolean _CFURLRequestAllowsUltraConstrainedNetworkAccess(CFURLRequestRef request);
__attribute__((visibility("hidden"))) Boolean _CFURLRequestRequiresDNSSECValidation(CFURLRequestRef request);
Boolean CFURLRequestAllowsPersistentDNS(CFURLRequestRef request);
Boolean CFURLRequestAssumesHTTP3Capable(CFURLRequestRef request);
CFStringRef CFURLRequestGetCookiePartitionIdentifier(CFURLRequestRef request);
CFURLRequestAttribution CFURLRequestGetAttribution(CFURLRequestRef request);
CFStringRef CFURLRequestCopyHTTPMethod(CFURLRequestRef request);
CFStringRef CFURLRequestCopyHTTPVersion(CFURLRequestRef request);
CFStringRef CFURLRequestCopyValueForHTTPField(CFURLRequestRef request, CFStringRef field);
CFArrayRef CFURLRequestCopyHTTPFields(CFURLRequestRef request);
CFArrayRef CFURLRequestCopyHTTPValues(CFURLRequestRef request);
CFDictionaryRef CFURLRequestCopyAllHTTPFields(CFURLRequestRef request);
CFDataRef CFURLRequestGetHTTPBody(CFURLRequestRef request);
CFReadStreamRef CFURLRequestGetHTTPBodyStream(CFURLRequestRef request);
Boolean CFURLRequestShouldHandleCookes(CFURLRequestRef request);
Boolean CFURLRequestShouldUseHTTPPipelining(CFURLRequestRef request);
CFIndex CFURLRequestFirstFieldIndex(CFURLRequestRef request, CFStringRef key, CFIndex start);
CFStringRef CFURLRequestGetHeaderFieldValue(CFURLRequestRef request, CFStringRef key);

void _CFURLSetMutable(CFURLRequestRef request, Boolean canMutate);

CFMutableURLRequestRef CFURLRequestCreateMutableCopy(CFAllocatorRef allocator, CFURLRequestRef request);
Boolean CFURLRequestSetURL(CFMutableURLRequestRef request, CFURLRef url);
Boolean CFURLRequestSetCachePolicy(CFMutableURLRequestRef request, CFURLRequestCachePolicy policy);
Boolean CFURLRequestSetTimeout(CFMutableURLRequestRef request, CFTimeInterval timeout);
Boolean CFURLRequestSetMainDocumentURL(CFMutableURLRequestRef request, CFURLRef url);
Boolean CFURLRequestSetNetworkServiceType(CFMutableURLRequestRef request, CFURLRequestNetworkServiceType type);
Boolean CFURLRequestSetAllowsCellularAccess(CFMutableURLRequestRef request, Boolean allowed);
Boolean CFURLRequestSetAllowsExpensiveNetworkAccess(CFMutableURLRequestRef request, Boolean allowed);
Boolean CFURLRequestSetAllowsConstrainedNetworkAccess(CFMutableURLRequestRef request, Boolean allowed);
__attribute__((visibility("hidden"))) Boolean _CFURLRequestSetAllowsUltraConstrainedNetworkAccess(CFMutableURLRequestRef request, Boolean allowed);
__attribute__((visibility("hidden"))) Boolean _CFURLRequestSetRequiresDNSSECValidation(CFMutableURLRequestRef request, Boolean allowed);
Boolean CFURLRequestSetAllowsPersistentDNS(CFMutableURLRequestRef request, Boolean allowed);
Boolean CFURLRequestSetAssumesHTTP3Capable(CFMutableURLRequestRef request, Boolean capable);
Boolean CFURLRequestSetCookiePartitionIdentifier(CFMutableURLRequestRef request, CFStringRef identifier);
Boolean CFURLRequestSetAttribution(CFMutableURLRequestRef request, CFURLRequestAttribution attribution);
Boolean CFURLRequestSetHTTPMethod(CFMutableURLRequestRef request, CFStringRef method);
CFIndex CFURLRequestAddValueForHTTPField(CFMutableURLRequestRef request, CFStringRef field, CFStringRef value);
Boolean CFURLRequestSetHTTPFields(CFMutableURLRequestRef request, CFArrayRef keys, CFArrayRef values);
Boolean CFURLRequestRemoveHTTPField(CFMutableURLRequestRef request, CFIndex index);
Boolean CFURLRequestReplaceHTTPField(CFMutableURLRequestRef request, CFIndex index, CFStringRef value);
Boolean CFURLRequestSetHTTPBody(CFMutableURLRequestRef request, CFDataRef data);
Boolean CFURLRequestSetHTTPBodyStream(CFMutableURLRequestRef request, CFReadStreamRef stream);
void CFURLRequestSetHTTPRequestBody(CFMutableURLRequestRef request, CFDataRef body);
void CFURLRequestSetHTTPRequestBodyStream(CFMutableURLRequestRef request, CFReadStreamRef bodyStream);
Boolean CFURLRequestHandleCookies(CFMutableURLRequestRef request, Boolean enabled);

// The names that applications use for a request made from an HTTP message and for its header fields.
CFURLRequestRef CFURLRequestCreateHTTPRequest(CFAllocatorRef allocator, CFHTTPMessageRef message, CFArrayRef unused, CFURLRequestCachePolicy policy, CFTimeInterval timeout, CFURLRef mainDocumentURL);
CFMutableURLRequestRef CFURLRequestCreateMutableHTTPRequest(CFAllocatorRef allocator, CFHTTPMessageRef message, CFArrayRef unused, CFURLRequestCachePolicy policy, CFTimeInterval timeout, CFURLRef mainDocumentURL);
CFStringRef CFURLRequestCopyHTTPHeaderFieldValue(CFURLRequestRef request, CFStringRef field);
void CFURLRequestSetHTTPHeaderFieldValue(CFMutableURLRequestRef request, CFStringRef field, CFStringRef value);
void CFURLRequestAppendHTTPHeaderFieldValue(CFMutableURLRequestRef request, CFStringRef field, CFStringRef value);
void CFURLRequestSetMultipleHTTPHeaderFields(CFMutableURLRequestRef request, CFDictionaryRef fields);
void CFURLRequestSetShouldHandleHTTPCookies(CFMutableURLRequestRef request, Boolean shouldHandle);
Boolean CFURLRequestUseHTTPPipelining(CFMutableURLRequestRef request, Boolean enabled);

CF_EXPORT const CFStringRef _kCFURLCachePartitionKey;
CF_EXPORT const CFStringRef kCFURLRequestAllowAllPOSTCaching;
CF_EXPORT const CFStringRef kCFURLRequestContentDecoderSkipURLCheck;

typedef CFIndex CFURLRequestPriority;
CFURLRequestPriority CFURLRequestGetRequestPriority(CFURLRequestRef request);
void CFURLRequestSetRequestPriority(CFURLRequestRef request, CFURLRequestPriority priority);
void CFURLRequestSetShouldPipelineHTTP(CFURLRequestRef request, Boolean shouldPipeline, Boolean shouldPipelineNonIdempotent);
void CFURLRequestSetShouldStartSynchronously(CFURLRequestRef request, Boolean shouldStartSynchronously);
// NSURLProtocol's per-request properties (+propertyForKey:inRequest: and the like).
CFTypeRef _CFURLRequestCopyProtocolPropertyForKey(CFURLRequestRef request, CFStringRef key);
void _CFURLRequestSetProtocolProperty(CFURLRequestRef request, CFStringRef key, CFTypeRef value);
typedef const struct __CFURLStorageSession* CFURLStorageSessionRef;
void _CFURLRequestSetStorageSession(CFMutableURLRequestRef request, CFURLStorageSessionRef session);

CFHTTPMessageRef CFHTTPMessageCreateRequestFromURLRequest(CFAllocatorRef allocator, CFURLRequestRef request);

CFURLRequestRef _CFURLRequestCreateFromParcel(CFAllocatorRef allocator, CFPropertyListRef parcel);
CFPropertyListRef _CFURLRequestCreateParcel(CFURLRequestRef request);

__END_DECLS


#endif
