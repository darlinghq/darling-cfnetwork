//
//  CFNetServices.c
//  CFNetwork
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#include "CFBase.h"
#include "CFRuntime.h"
#include "CFNetServices.h"
#include "dns_sd.h"
#include <libkern/OSAtomic.h>
#include <pthread.h>
#include <string.h>

/* extern */ const SInt32 kCFStreamErrorDomainNetServices = 10;
/* extern */ const SInt32 kCFStreamErrorDomainMach = 11;

struct __CFNetService {
    CFRuntimeBase _base;
    CFStringRef domain;
    CFStringRef serviceType;
    CFStringRef name;
    UInt32 port;
    CFDataRef txtData;
    DNSServiceRef service;
    DNSServiceRef resolver;
};

struct __CFNetServiceMonitor {
    CFRuntimeBase _base;
};

// A network service browser: the callback of the client, the run loops it is scheduled on, and the search that is
// running, if any (a DNS-SD browse or domain enumeration, whose socket is a source of the run loops).
struct __CFNetServiceBrowser {
    CFRuntimeBase _base;
    pthread_mutex_t lock;
    CFNetServiceBrowserClientCallBack callback;
    CFNetServiceClientContext client;
    CFMutableArrayRef loops;      // run loops and modes the browser is scheduled on, in pairs
    DNSServiceRef search;
    CFSocketRef searchSocket;
    CFRunLoopSourceRef searchSource;
    CFRunLoopSourceRef notifySource; // delivers the end of a search to the client
    CFRunLoopRef syncLoop;        // the run loop of a thread that waits in a synchronous search
    Boolean invalid;
    Boolean searching;
    Boolean stopPending;          // the client is still to be told that the search was stopped
    CFStreamError stopError;      // what the client is told, and what a synchronous search ends with
};

static void __CFNetServiceDeallocate(CFTypeRef cf) {
    struct __CFNetService *service = (struct __CFNetService *)cf;
    if (service->domain != NULL) {
        CFRelease(service->domain);
    }
    if (service->serviceType != NULL) {
        CFRelease(service->serviceType);
    }
    if (service->name != NULL) {
        CFRelease(service->name);
    }
}

static void __CFNetServiceMonitorDeallocate(CFTypeRef cf) {
    struct __CFNetServiceMonitor *monitor = (struct __CFNetServiceMonitor *)cf;
}

static void __CFNetServiceBrowserInvalidate(struct __CFNetServiceBrowser *browser);

static void __CFNetServiceBrowserDeallocate(CFTypeRef cf) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)cf;
    __CFNetServiceBrowserInvalidate(browser);
    if (browser->loops != NULL) {
        CFRelease(browser->loops);
    }
    if (browser->notifySource != NULL) {
        CFRunLoopSourceInvalidate(browser->notifySource);
        CFRelease(browser->notifySource);
    }
    pthread_mutex_destroy(&browser->lock);
}

static CFTypeID __kCFNetServiceTypeID = _kCFRuntimeNotATypeID;
static CFTypeID __kCFNetServiceMonitorTypeID = _kCFRuntimeNotATypeID;
static CFTypeID __kCFNetServiceBrowserTypeID = _kCFRuntimeNotATypeID;

static const CFRuntimeClass __CFNetServiceClass = {
    _kCFRuntimeScannedObject,
    "CFNetService",
    NULL,
    NULL,
    __CFNetServiceDeallocate,
    NULL,
    NULL,
    NULL,
    NULL
};

static const CFRuntimeClass __CFNetServiceMonitorClass = {
    _kCFRuntimeScannedObject,
    "CFNetServiceMonitor",
    NULL,
    NULL,
    __CFNetServiceMonitorDeallocate,
    NULL,
    NULL,
    NULL,
    NULL
};

static const CFRuntimeClass __CFNetServiceBrowserClass = {
    _kCFRuntimeScannedObject,
    "CFNetServiceBrowser",
    NULL,
    NULL,
    __CFNetServiceBrowserDeallocate,
    NULL,
    NULL,
    NULL,
    NULL
};


static void __CFNetServiceInitialize(void) {
    __kCFNetServiceTypeID = _CFRuntimeRegisterClass(&__CFNetServiceClass);
}

static void __CFNetServiceMonitorInitialize(void) {
    __kCFNetServiceMonitorTypeID = _CFRuntimeRegisterClass(&__CFNetServiceMonitorClass);
}

static void __CFNetServiceBrowserInitialize(void) {
    __kCFNetServiceBrowserTypeID = _CFRuntimeRegisterClass(&__CFNetServiceBrowserClass);
}

CFTypeID CFNetServiceGetTypeID(void) {
    if (__kCFNetServiceTypeID == _kCFRuntimeNotATypeID) {
        __CFNetServiceInitialize();
    }
    return __kCFNetServiceTypeID;
}

CFTypeID CFNetServiceMonitorGetTypeID(void) {
    if (__kCFNetServiceMonitorTypeID == _kCFRuntimeNotATypeID) {
        __CFNetServiceMonitorInitialize();
    }
    return __kCFNetServiceMonitorTypeID;
}

CFTypeID CFNetServiceBrowserGetTypeID(void) {
    if (__kCFNetServiceBrowserTypeID == _kCFRuntimeNotATypeID) {
        __CFNetServiceBrowserInitialize();
    }
    return __kCFNetServiceBrowserTypeID;
}

static struct __CFNetService *_CFNetServiceCreate(CFAllocatorRef allocator) {
    CFIndex size = sizeof(struct __CFNetService) - sizeof(CFRuntimeBase);
    return (struct __CFNetService *)_CFRuntimeCreateInstance(allocator, CFNetServiceGetTypeID(), size, NULL);
}

static struct __CFNetServiceMonitor *_CFNetServiceMonitorCreate(CFAllocatorRef allocator) {
    CFIndex size = sizeof(struct __CFNetServiceMonitor) - sizeof(CFRuntimeBase);
    return (struct __CFNetServiceMonitor *)_CFRuntimeCreateInstance(allocator, CFNetServiceMonitorGetTypeID(), size, NULL);
}

static struct __CFNetServiceBrowser *_CFNetServiceBrowserCreate(CFAllocatorRef allocator) {
    CFIndex size = sizeof(struct __CFNetServiceBrowser) - sizeof(CFRuntimeBase);
    return (struct __CFNetServiceBrowser *)_CFRuntimeCreateInstance(allocator, CFNetServiceBrowserGetTypeID(), size, NULL);
}

static void (*multicastLock)() = NULL;
static void (*multicastUnlock)() = NULL;
static int32_t lockState = 0;

static void _CFNetServiceMulticastAquire() {
    if (OSAtomicIncrement32(&lockState) == 1) {
        if (multicastLock != NULL) {
            multicastLock();
        }
    }
}

static void _CFNetServiceMulticastRelinquish() {
    if (OSAtomicDecrement32(&lockState) == 0) {
        if (multicastUnlock != NULL) {
            multicastUnlock();
        }
    }
}

void _CFNetServiceRegisterMulticastLock(void (*lock)(), void (*unlock)()) {
    multicastLock = lock;
    multicastUnlock = unlock;
}

CFNetServiceRef CFNetServiceCreate(CFAllocatorRef alloc, CFStringRef domain, CFStringRef serviceType, CFStringRef name, UInt32 port) {
    struct __CFNetService *service = _CFNetServiceCreate(alloc);
    if (domain != NULL) {
        service->domain = CFStringCreateCopy(alloc, domain);
    }
    if (serviceType != NULL) {
        service->serviceType = CFStringCreateCopy(alloc, serviceType);
    }
    if (name != NULL) {
        service->name = CFStringCreateCopy(alloc, name);
    }
    service->port = port;
    return service;
}

CFNetServiceRef CFNetServiceCreateCopy(CFAllocatorRef alloc, CFNetServiceRef service) {
    return CFNetServiceCreate(alloc, service->domain, service->serviceType, service->name, service->port);
}

CFStringRef CFNetServiceGetDomain(CFNetServiceRef theService) {
    return theService->domain;
}

CFStringRef CFNetServiceGetType(CFNetServiceRef theService) {
    return theService->serviceType;
}

CFStringRef CFNetServiceGetName(CFNetServiceRef theService) {
    return theService->name;
}

static inline Boolean _CFUTF8String(const char **str, char *buffer, size_t sz, CFStringRef string) {
    if (string == NULL) {
        *str = NULL;
        return true;
    }
    *str = CFStringGetCStringPtr(string, kCFStringEncodingUTF8);
    if (*str == NULL) {
        if (CFStringGetCString(string, buffer, sz, kCFStringEncodingUTF8)) {
            *str = buffer;
        }
        if (*str == NULL) {
            
            return false;
        }
    }
    return true;
}

#define BUFSIZE 256

static void _CFNetServiceRegistered(DNSServiceRef sdRef, DNSServiceFlags flags, DNSServiceErrorType errorCode, const char *name, const char *regtype, const char *domain, void *context) {
    CFNetServiceRef theService = (CFNetServiceRef)context;

    CFRelease(theService); // balance registration
}

Boolean CFNetServiceRegisterWithOptions(CFNetServiceRef theService, CFOptionFlags options, CFStreamError *error) {
    char nameBuffer[BUFSIZE];
    char typeBuffer[BUFSIZE];
    char domainBuffer[BUFSIZE];

    const char *name = NULL;
    const char *type = NULL;
    const char *domain = NULL;

    if (!_CFUTF8String(&name, (char *)nameBuffer, BUFSIZE, theService->name)) {
        // TODO: populate error here
        return false;
    }
    if (!_CFUTF8String(&type, (char *)typeBuffer, BUFSIZE, theService->serviceType)) {
        // TODO: populate error here
        return false;
    }
    if (!_CFUTF8String(&domain, (char *)domainBuffer, BUFSIZE, theService->domain)) {
        // TODO: populate error here
        return false;
    }
    
    uint16_t txtLen = 0;
    const void *txtRecord = NULL;
    if (theService->txtData != NULL) {
        txtRecord = CFDataGetBytePtr(theService->txtData);
        txtLen = CFDataGetLength(theService->txtData);
    }
    CFRetain(theService); // retain across registration
    _CFNetServiceMulticastAquire();
    DNSServiceErrorType err = DNSServiceRegister(&theService->service, 0, kDNSServiceInterfaceIndexAny, name, type, domain, NULL,
                                                 htons(theService->port), txtLen, txtRecord, &_CFNetServiceRegistered, theService);

    return err == kDNSServiceErr_NoError;
}

static void _CFNetServiceResolved(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                                  const char *fullname, const char *hosttarget, uint16_t port, uint16_t txtLen,
                                  const unsigned char *txtRecord, void *context) {
    CFNetServiceRef theService = (CFNetServiceRef)context;
    CFRelease(theService); // balance resolve
}

Boolean CFNetServiceResolveWithTimeout(CFNetServiceRef theService, CFTimeInterval timeout, CFStreamError *error) {
    char nameBuffer[BUFSIZE];
    char typeBuffer[BUFSIZE];
    char domainBuffer[BUFSIZE];

    const char *name = NULL;
    const char *type = NULL;
    const char *domain = NULL;

    if (!_CFUTF8String(&name, (char *)nameBuffer, BUFSIZE, theService->name)) {
        // TODO: populate error here
        return false;
    }
    if (!_CFUTF8String(&type, (char *)typeBuffer, BUFSIZE, theService->serviceType)) {
        // TODO: populate error here
        return false;
    }
    if (!_CFUTF8String(&domain, (char *)domainBuffer, BUFSIZE, theService->domain)) {
        // TODO: populate error here
        return false;
    }

    CFRetain(theService); // retain across resolution
    _CFNetServiceMulticastAquire();
    DNSServiceErrorType err = DNSServiceResolve(&theService->resolver, 0, kDNSServiceInterfaceIndexAny,
                                                name, type, domain, &_CFNetServiceResolved, theService);
    return err == kDNSServiceErr_NoError;
}

void CFNetServiceCancel(CFNetServiceRef theService) {
    _CFNetServiceMulticastRelinquish();
}

CFStringRef CFNetServiceGetTargetHost(CFNetServiceRef theService) {
    return NULL;
}

SInt32 CFNetServiceGetPortNumber(CFNetServiceRef theService) {
    return -1;
}

CFArrayRef CFNetServiceGetAddressing(CFNetServiceRef theService) {
    return NULL;
}

CFDataRef CFNetServiceGetTXTData(CFNetServiceRef theService) {
    return theService->txtData;
}

Boolean CFNetServiceSetTXTData(CFNetServiceRef theService, CFDataRef txtRecord) {
    return false;
}

CFDictionaryRef CFNetServiceCreateDictionaryWithTXTData(CFAllocatorRef alloc, CFDataRef txtRecord) {
    return NULL;
}

CFDataRef CFNetServiceCreateTXTDataWithDictionary(CFAllocatorRef alloc, CFDictionaryRef keyValuePairs) {
    return NULL;
}

Boolean CFNetServiceSetClient(CFNetServiceRef theService, CFNetServiceClientCallBack clientCB, CFNetServiceClientContext *clientContext) {
    return false;
}

void CFNetServiceScheduleWithRunLoop(CFNetServiceRef theService, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    _CFNetServiceMulticastAquire();
}

void CFNetServiceUnscheduleFromRunLoop(CFNetServiceRef theService, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    _CFNetServiceMulticastRelinquish();
}

CFNetServiceMonitorRef CFNetServiceMonitorCreate(CFAllocatorRef alloc, CFNetServiceRef theService, CFNetServiceMonitorClientCallBack clientCB, CFNetServiceClientContext *clientContext) {
    return NULL;
}

void CFNetServiceMonitorInvalidate(CFNetServiceMonitorRef monitor) {

}

Boolean CFNetServiceMonitorStart(CFNetServiceMonitorRef monitor, CFNetServiceMonitorType recordType, CFStreamError *error) {
    _CFNetServiceMulticastAquire();
    return false;
}

void CFNetServiceMonitorStop(CFNetServiceMonitorRef monitor, CFStreamError *error) {
    _CFNetServiceMulticastRelinquish();
}

void CFNetServiceMonitorScheduleWithRunLoop(CFNetServiceMonitorRef monitor, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    _CFNetServiceMulticastAquire();
}

void CFNetServiceMonitorUnscheduleFromRunLoop(CFNetServiceMonitorRef monitor, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    _CFNetServiceMulticastRelinquish();
}

// ---- the browser ----------------------------------------------------------------------------------------------

#define kBrowserSyncMode CFSTR("CFNetServiceBrowserSynchronousMode")

static void __CFNetServiceBrowserSetError(CFStreamError *error, CFIndex code) {
    if (error != NULL) {
        error->domain = kCFStreamErrorDomainNetServices;
        error->error = (SInt32)code;
    }
}

// Calls the client of the browser (not with the lock held, the client may call back into the browser)
static void __CFNetServiceBrowserNotify(struct __CFNetServiceBrowser *browser, CFOptionFlags flags, CFTypeRef what, CFStreamError *error) {
    pthread_mutex_lock(&browser->lock);
    CFNetServiceBrowserClientCallBack callback = browser->invalid ? NULL : browser->callback;
    void *info = browser->client.info;
    pthread_mutex_unlock(&browser->lock);
    if (callback != NULL) {
        CFRetain(browser);
        callback(browser, flags, what, error, info);
        CFRelease(browser);
    }
}

// The search was stopped: the client is told once, from the run loop the browser is scheduled on
static void __CFNetServiceBrowserEnded(void *info) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)info;
    pthread_mutex_lock(&browser->lock);
    Boolean pending = browser->stopPending && !browser->invalid;
    CFStreamError stopError = browser->stopError;
    browser->stopPending = false;
    pthread_mutex_unlock(&browser->lock);
    if (pending) {
        __CFNetServiceBrowserNotify(browser, 0, NULL, &stopError);
    }
}

static void __CFNetServiceBrowserAddSource(struct __CFNetServiceBrowser *browser, CFRunLoopSourceRef source) {
    if (source == NULL || browser->loops == NULL) {
        return;
    }
    for (CFIndex i = 0; i + 1 < CFArrayGetCount(browser->loops); i += 2) {
        CFRunLoopAddSource((CFRunLoopRef)CFArrayGetValueAtIndex(browser->loops, i), source,
                           (CFStringRef)CFArrayGetValueAtIndex(browser->loops, i + 1));
    }
}

static void __CFNetServiceBrowserRemoveSource(struct __CFNetServiceBrowser *browser, CFRunLoopSourceRef source) {
    if (source == NULL || browser->loops == NULL) {
        return;
    }
    for (CFIndex i = 0; i + 1 < CFArrayGetCount(browser->loops); i += 2) {
        CFRunLoopRemoveSource((CFRunLoopRef)CFArrayGetValueAtIndex(browser->loops, i), source,
                              (CFStringRef)CFArrayGetValueAtIndex(browser->loops, i + 1));
    }
}

static void __CFNetServiceBrowserWake(struct __CFNetServiceBrowser *browser) {
    if (browser->loops != NULL) {
        for (CFIndex i = 0; i + 1 < CFArrayGetCount(browser->loops); i += 2) {
            CFRunLoopWakeUp((CFRunLoopRef)CFArrayGetValueAtIndex(browser->loops, i));
        }
    }
    if (browser->syncLoop != NULL) {
        CFRunLoopWakeUp(browser->syncLoop);
    }
}

// Ends the search that is running, if any. Called with the lock held; returns whether there was one.
static Boolean __CFNetServiceBrowserEndSearch(struct __CFNetServiceBrowser *browser) {
    if (!browser->searching) {
        return false;
    }
    browser->searching = false;
    if (browser->searchSource != NULL) {
        __CFNetServiceBrowserRemoveSource(browser, browser->searchSource);
        CFRelease(browser->searchSource);
        browser->searchSource = NULL;
    }
    if (browser->searchSocket != NULL) {
        CFSocketInvalidate(browser->searchSocket);
        CFRelease(browser->searchSocket);
        browser->searchSocket = NULL;
    }
    if (browser->search != NULL) {
        DNSServiceRefDeallocate(browser->search);
        browser->search = NULL;
    }
    _CFNetServiceMulticastRelinquish();
    return true;
}

static void __CFNetServiceBrowserInvalidate(struct __CFNetServiceBrowser *browser) {
    pthread_mutex_lock(&browser->lock);
    if (browser->invalid) {
        pthread_mutex_unlock(&browser->lock);
        return;
    }
    browser->invalid = true;
    browser->stopPending = false;
    __CFNetServiceBrowserEndSearch(browser);
    __CFNetServiceBrowserRemoveSource(browser, browser->notifySource);
    __CFNetServiceBrowserWake(browser);
    if (browser->loops != NULL) {
        CFArrayRemoveAllValues(browser->loops);
    }
    void *info = browser->client.info;
    CFAllocatorReleaseCallBack release = browser->client.release;
    browser->client.info = NULL;
    browser->client.release = NULL;
    browser->callback = NULL;
    pthread_mutex_unlock(&browser->lock);
    if (info != NULL && release != NULL) {
        release(info);
    }
}

static void __CFNetServiceBrowserSocketReady(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *info) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)info;
    pthread_mutex_lock(&browser->lock);
    DNSServiceRef search = browser->search;
    pthread_mutex_unlock(&browser->lock);
    if (search != NULL) {
        DNSServiceProcessResult(search);
    }
}

static CFStringRef __CFNetServiceBrowserString(const char *utf8) {
    return utf8 != NULL ? CFStringCreateWithCString(NULL, utf8, kCFStringEncodingUTF8) : NULL;
}

static void __CFNetServiceBrowserFound(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                                       const char *name, const char *regtype, const char *domain, void *context) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)context;
    CFStreamError error = { 0, 0 };
    CFOptionFlags result = 0;
    if (errorCode != kDNSServiceErr_NoError) {
        __CFNetServiceBrowserSetError(&error, kCFNetServicesErrorUnknown);
    }
    if (flags & kDNSServiceFlagsMoreComing) {
        result |= kCFNetServiceFlagMoreComing;
    }
    if (!(flags & kDNSServiceFlagsAdd)) {
        result |= kCFNetServiceFlagRemove;
    }
    CFStringRef n = __CFNetServiceBrowserString(name);
    CFStringRef t = __CFNetServiceBrowserString(regtype);
    CFStringRef d = __CFNetServiceBrowserString(domain);
    CFNetServiceRef service = CFNetServiceCreate(NULL, d, t, n, 0);
    __CFNetServiceBrowserNotify(browser, result, service, &error);
    if (service != NULL) CFRelease(service);
    if (n != NULL) CFRelease(n);
    if (t != NULL) CFRelease(t);
    if (d != NULL) CFRelease(d);
}

static void __CFNetServiceBrowserFoundDomain(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                                             const char *replyDomain, void *context) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)context;
    CFStreamError error = { 0, 0 };
    CFOptionFlags result = kCFNetServiceFlagIsDomain;
    if (errorCode != kDNSServiceErr_NoError) {
        __CFNetServiceBrowserSetError(&error, kCFNetServicesErrorUnknown);
    }
    if (flags & kDNSServiceFlagsMoreComing) {
        result |= kCFNetServiceFlagMoreComing;
    }
    if (flags & kDNSServiceFlagsDefault) {
        result |= kCFNetServiceFlagIsDefault;
    }
    if (!(flags & kDNSServiceFlagsAdd)) {
        result |= kCFNetServiceFlagRemove;
    }
    CFStringRef d = __CFNetServiceBrowserString(replyDomain);
    __CFNetServiceBrowserNotify(browser, result, d, &error);
    if (d != NULL) CFRelease(d);
}

// Starts a search: of domains (services == NULL) or of the services of a type. Asynchronous when the browser is
// scheduled on a run loop, else the call runs the search until another thread stops it.
static Boolean __CFNetServiceBrowserSearch(struct __CFNetServiceBrowser *browser, Boolean domains, Boolean registrationDomains,
                                           CFStringRef domain, CFStringRef serviceType, CFStreamError *error) {
    char typeBuffer[BUFSIZE];
    char domainBuffer[BUFSIZE];
    const char *type = NULL;
    const char *domainName = NULL;
    if (!domains && (domain == NULL || serviceType == NULL)) {
        __CFNetServiceBrowserSetError(error, kCFNetServicesErrorBadArgument);
        return false;
    }
    if (!domains && (!_CFUTF8String(&type, typeBuffer, BUFSIZE, serviceType) || !_CFUTF8String(&domainName, domainBuffer, BUFSIZE, domain))) {
        __CFNetServiceBrowserSetError(error, kCFNetServicesErrorBadArgument);
        return false;
    }

    pthread_mutex_lock(&browser->lock);
    if (browser->invalid) {
        pthread_mutex_unlock(&browser->lock);
        __CFNetServiceBrowserSetError(error, kCFNetServicesErrorInvalid);
        return false;
    }
    if (browser->searching) {
        pthread_mutex_unlock(&browser->lock);
        __CFNetServiceBrowserSetError(error, kCFNetServicesErrorInProgress);
        return false;
    }

    DNSServiceRef search = NULL;
    DNSServiceErrorType dnsError;
    _CFNetServiceMulticastAquire();
    if (domains) {
        dnsError = DNSServiceEnumerateDomains(&search, registrationDomains ? kDNSServiceFlagsRegistrationDomains : kDNSServiceFlagsBrowseDomains,
                                              kDNSServiceInterfaceIndexAny, __CFNetServiceBrowserFoundDomain, browser);
    } else {
        dnsError = DNSServiceBrowse(&search, 0, kDNSServiceInterfaceIndexAny, type, domainName[0] != '\0' ? domainName : NULL,
                                    __CFNetServiceBrowserFound, browser);
    }
    if (dnsError != kDNSServiceErr_NoError) {
        _CFNetServiceMulticastRelinquish();
        pthread_mutex_unlock(&browser->lock);
        __CFNetServiceBrowserSetError(error, kCFNetServicesErrorUnknown);
        return false;
    }
    browser->search = search;
    browser->searching = true;
    browser->stopPending = false;
    memset(&browser->stopError, 0, sizeof(browser->stopError));

    // The results arrive on the socket of the DNS-SD connection; without one there is nothing to wait for
    int fd = search != NULL ? DNSServiceRefSockFD(search) : -1;
    if (fd >= 0) {
        CFSocketContext context = { 0, browser, NULL, NULL, NULL };
        browser->searchSocket = CFSocketCreateWithNative(NULL, fd, kCFSocketReadCallBack, __CFNetServiceBrowserSocketReady, &context);
        if (browser->searchSocket != NULL) {
            // The descriptor belongs to the DNS-SD connection
            CFSocketSetSocketFlags(browser->searchSocket, CFSocketGetSocketFlags(browser->searchSocket) & ~kCFSocketCloseOnInvalidate);
            browser->searchSource = CFSocketCreateRunLoopSource(NULL, browser->searchSocket, 0);
        }
    }

    Boolean synchronous = browser->loops == NULL || CFArrayGetCount(browser->loops) == 0;
    if (!synchronous) {
        __CFNetServiceBrowserAddSource(browser, browser->searchSource);
        pthread_mutex_unlock(&browser->lock);
        return true;
    }

    // Synchronous: the calling thread runs the search in a private mode until it is stopped (or the browser invalidated)
    CFRunLoopRef loop = CFRunLoopGetCurrent();
    browser->syncLoop = loop;
    if (browser->searchSource != NULL) {
        CFRunLoopAddSource(loop, browser->searchSource, kBrowserSyncMode);
    }
    CFRetain(browser);
    while (browser->searching && !browser->invalid) {
        pthread_mutex_unlock(&browser->lock);
        CFRunLoopRunInMode(kBrowserSyncMode, 0.5, true);
        pthread_mutex_lock(&browser->lock);
    }
    browser->syncLoop = NULL;
    CFStreamError stopError = browser->stopError;
    pthread_mutex_unlock(&browser->lock);
    CFRelease(browser);
    // The search ends with the error that the stop gave: a search that ends with one fails
    if (error != NULL) {
        *error = stopError;
    }
    return stopError.error == 0;
}

CFNetServiceBrowserRef CFNetServiceBrowserCreate(CFAllocatorRef alloc, CFNetServiceBrowserClientCallBack clientCB, CFNetServiceClientContext *clientContext) {
    if (clientCB == NULL || clientContext == NULL) {
        return NULL;
    }
    struct __CFNetServiceBrowser *browser = _CFNetServiceBrowserCreate(alloc);
    if (browser == NULL) {
        return NULL;
    }
    // The record is zeroed but for the runtime's header
    memset((char *)browser + sizeof(CFRuntimeBase), 0, sizeof(*browser) - sizeof(CFRuntimeBase));
    pthread_mutex_init(&browser->lock, NULL);
    browser->callback = clientCB;
    browser->client = *clientContext;
    if (browser->client.info != NULL && browser->client.retain != NULL) {
        browser->client.info = (void *)browser->client.retain(browser->client.info);
    }
    browser->loops = CFArrayCreateMutable(alloc, 0, &kCFTypeArrayCallBacks);
    CFRunLoopSourceContext sourceContext;
    memset(&sourceContext, 0, sizeof(sourceContext));
    sourceContext.info = browser;
    sourceContext.perform = __CFNetServiceBrowserEnded;
    browser->notifySource = CFRunLoopSourceCreate(alloc, 0, &sourceContext);
    if (browser->loops == NULL || browser->notifySource == NULL) {
        CFRelease(browser);
        return NULL;
    }
    return browser;
}

void CFNetServiceBrowserInvalidate(CFNetServiceBrowserRef browser) {
    if (browser != NULL) {
        __CFNetServiceBrowserInvalidate(browser);
    }
}

Boolean CFNetServiceBrowserSearchForDomains(CFNetServiceBrowserRef browser, Boolean registrationDomains, CFStreamError *error) {
    if (browser == NULL) {
        return false;
    }
    return __CFNetServiceBrowserSearch(browser, true, registrationDomains, NULL, NULL, error);
}

Boolean CFNetServiceBrowserSearchForServices(CFNetServiceBrowserRef browser, CFStringRef domain, CFStringRef serviceType, CFStreamError *error) {
    if (browser == NULL) {
        return false;
    }
    return __CFNetServiceBrowserSearch(browser, false, false, domain, serviceType, error);
}

void CFNetServiceBrowserStopSearch(CFNetServiceBrowserRef browser, CFStreamError *error) {
    if (browser == NULL) {
        return;
    }
    pthread_mutex_lock(&browser->lock);
    Boolean scheduled = browser->loops != NULL && CFArrayGetCount(browser->loops) > 0;
    if (browser->searching) {
        // The error of the stop is what the client is told; without one the search was cancelled
        if (error != NULL) {
            browser->stopError = *error;
        } else {
            __CFNetServiceBrowserSetError(&browser->stopError, kCFNetServicesErrorCancel);
        }
    }
    if (__CFNetServiceBrowserEndSearch(browser) && scheduled) {
        // The client hears that the search ended from its run loop
        browser->stopPending = true;
        CFRunLoopSourceSignal(browser->notifySource);
    }
    __CFNetServiceBrowserWake(browser);
    pthread_mutex_unlock(&browser->lock);
}

void CFNetServiceBrowserScheduleWithRunLoop(CFNetServiceBrowserRef browser, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    if (browser == NULL || runLoop == NULL || runLoopMode == NULL) {
        return;
    }
    pthread_mutex_lock(&browser->lock);
    if (!browser->invalid) {
        CFArrayAppendValue(browser->loops, runLoop);
        CFArrayAppendValue(browser->loops, runLoopMode);
        CFRunLoopAddSource(runLoop, browser->notifySource, runLoopMode);
        if (browser->searchSource != NULL) {
            CFRunLoopAddSource(runLoop, browser->searchSource, runLoopMode);
        }
    }
    pthread_mutex_unlock(&browser->lock);
}

void CFNetServiceBrowserUnscheduleFromRunLoop(CFNetServiceBrowserRef browser, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    if (browser == NULL || runLoop == NULL || runLoopMode == NULL) {
        return;
    }
    pthread_mutex_lock(&browser->lock);
    for (CFIndex i = 0; i + 1 < CFArrayGetCount(browser->loops); i += 2) {
        if (CFArrayGetValueAtIndex(browser->loops, i) == runLoop && CFEqual(CFArrayGetValueAtIndex(browser->loops, i + 1), runLoopMode)) {
            CFRunLoopRemoveSource(runLoop, browser->notifySource, runLoopMode);
            if (browser->searchSource != NULL) {
                CFRunLoopRemoveSource(runLoop, browser->searchSource, runLoopMode);
            }
            CFArrayRemoveValueAtIndex(browser->loops, i + 1);
            CFArrayRemoveValueAtIndex(browser->loops, i);
            break;
        }
    }
    pthread_mutex_unlock(&browser->lock);
}

Boolean CFNetServiceRegister(CFNetServiceRef theService, CFStreamError *error) {
    return false;
}

Boolean CFNetServiceResolve(CFNetServiceRef theService, CFStreamError *error) {
    return false;
}

CFStringRef CFNetServiceGetProtocolSpecificInformation(CFNetServiceRef theService) {
    return NULL;
}

void CFNetServiceSetProtocolSpecificInformation(CFNetServiceRef theService, CFStringRef theInfo) {

}
