//
//  CFNetServices.c
//  CFNetwork
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#include "CFBase.h"
#include "CFRuntime.h"
#include "CFNumber.h"
#include "CFSet.h"
#include "CFNetServices.h"
#include "dns_sd.h"
#include <libkern/OSAtomic.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

/* extern */ const SInt32 kCFStreamErrorDomainNetServices = 10;
/* extern */ const SInt32 kCFStreamErrorDomainMach = 11;

// Private to Foundation, which declares the same (NSNetServices.m): what the public client callback cannot say, a
// successful registration and the end of a resolution that found something. Set after CFNetServiceSetClient.
enum {
    _kCFNetServiceEventRegistered = 1,
    _kCFNetServiceEventResolveFinished = 2,
};
typedef void (*_CFNetServiceEventCallBack)(CFNetServiceRef service, CFIndex event, void *info);

enum {
    kServiceIdle,
    kServiceRegistering,
    kServiceResolving,
};

// What belongs to one call of register or resolve, on the stack of that call: another thread may cancel it and start
// the next one before a synchronous call is back
typedef struct {
    CFRunLoopRef syncLoop;        // NULL when the operation is asynchronous
    CFStreamError error;          // what the call fails with
} __CFNetServiceCall;

// The client context, held by the service and by each callback that is running
typedef struct {
    volatile int32_t references;
    CFNetServiceClientCallBack callback;
    CFNetServiceClientContext context;
} __CFNetServiceClient;

// Services and browsers are reached from their sockets, timers and run loop sources by a number that is never used
// again, not by address: a callback that is on its way when the object dies finds nothing. Their contexts retain
// nothing, so the last release by the client ends what is running.
typedef struct {
    CFRuntimeBase _base;
    void *identifier;
    CFIndex holds;                // how many of the retains are ours
} __CFNetServiceObject;

// CoreFoundation's retain that fails for an object that is being finalized
extern CFTypeRef _CFTryRetain(CFTypeRef cf);

static pthread_mutex_t __CFNetServiceTableLock = PTHREAD_MUTEX_INITIALIZER; // no other lock is taken under it
static CFMutableDictionaryRef __CFNetServiceTable;
static uintptr_t __CFNetServiceLastIdentifier;

static void __CFNetServiceRegisterObject(__CFNetServiceObject *object) {
    pthread_mutex_lock(&__CFNetServiceTableLock);
    if (__CFNetServiceTable == NULL) {
        __CFNetServiceTable = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    }
    object->identifier = (void *)++__CFNetServiceLastIdentifier;
    CFDictionarySetValue(__CFNetServiceTable, object->identifier, object);
    pthread_mutex_unlock(&__CFNetServiceTableLock);
}

// The first thing a finalizer does
static void __CFNetServiceForgetObject(__CFNetServiceObject *object) {
    pthread_mutex_lock(&__CFNetServiceTableLock);
    CFDictionaryRemoveValue(__CFNetServiceTable, object->identifier);
    pthread_mutex_unlock(&__CFNetServiceTableLock);
}

// The object with this number, held, or NULL if it is gone
static void *__CFNetServiceFindObject(void *identifier) {
    pthread_mutex_lock(&__CFNetServiceTableLock);
    __CFNetServiceObject *object = (__CFNetServiceObject *)CFDictionaryGetValue(__CFNetServiceTable, identifier);
    if (object != NULL && _CFTryRetain(object) == NULL) {
        object = NULL;
    }
    if (object != NULL) {
        object->holds++;
    }
    pthread_mutex_unlock(&__CFNetServiceTableLock);
    return object;
}

static void __CFNetServiceHold(void *cf) {
    pthread_mutex_lock(&__CFNetServiceTableLock);
    ((__CFNetServiceObject *)cf)->holds++;
    CFRetain(cf);
    pthread_mutex_unlock(&__CFNetServiceTableLock);
}

static void __CFNetServiceUnhold(void *cf) {
    pthread_mutex_lock(&__CFNetServiceTableLock);
    ((__CFNetServiceObject *)cf)->holds--;
    pthread_mutex_unlock(&__CFNetServiceTableLock);
    CFRelease(cf);
}

// Whether the client has given up all its references: then it hears nothing more
static Boolean __CFNetServiceIsAbandoned(void *cf) {
    pthread_mutex_lock(&__CFNetServiceTableLock);
    Boolean abandoned = CFGetRetainCount(cf) <= ((__CFNetServiceObject *)cf)->holds;
    pthread_mutex_unlock(&__CFNetServiceTableLock);
    return abandoned;
}

struct __CFNetService {
    CFRuntimeBase _base;
    void *identifier;             // as in __CFNetServiceObject
    CFIndex holds;
    CFStringRef domain;
    CFStringRef serviceType;
    CFStringRef name;
    UInt32 port;                  // host byte order
    CFDataRef txtData;
    CFStringRef targetHost;
    CFMutableArrayRef addresses;

    pthread_mutex_t lock;
    __CFNetServiceClient *client;
    _CFNetServiceEventCallBack eventCallback;
    CFMutableArrayRef loops;      // run loops and modes the service is scheduled on, in pairs

    int operation;
    UInt32 generation;            // changes when an operation ends
    __CFNetServiceCall *call;     // the running operation's, while it is being started or is synchronous
    DNSServiceRef ref;            // the registration, the resolve or the address query
    CFSocketRef socket;
    CFRunLoopSourceRef source;
    CFRunLoopTimerRef timer;

    // Recorded by the DNS-SD replies
    Boolean published;
    Boolean newlyPublished;
    Boolean replied;
    Boolean addressQuery;
    uint32_t replyInterface;
    CFIndex newAddresses;
    SInt32 failure;
};

struct __CFNetServiceMonitor {
    CFRuntimeBase _base;
};

// A network service browser: the callback of the client, the run loops it is scheduled on, and the search that is
// running, if any (a DNS-SD browse or domain enumeration, whose socket is a source of the run loops).
struct __CFNetServiceBrowser {
    CFRuntimeBase _base;
    void *identifier;             // as in __CFNetServiceObject
    CFIndex holds;
    pthread_mutex_t lock;
    __CFNetServiceClient *client; // the context, shared with the callbacks that are running
    CFMutableArrayRef loops;      // run loops and modes the browser is scheduled on, in pairs
    DNSServiceRef search;
    CFSocketRef searchSocket;
    CFRunLoopSourceRef searchSource;
    CFRunLoopSourceRef notifySource; // delivers the end of a search to the client
    CFRunLoopRef syncLoop;        // the run loop of a thread that waits in a synchronous search
    Boolean invalid;
    Boolean searching;
    CFStreamError stopError;      // what the client is told, and what a synchronous search ends with
    CFMutableDataRef ended;       // the errors of the stopped searches the client is still to be told of
    CFMutableDictionaryRef interfaces; // for each service found, the interfaces it is on
    CFMutableArrayRef reports;    // what the replies said and the client is still to be told
    CFMutableDataRef reportFlags; // the flags of each of them
    Boolean moreReplies;          // the last reply announced another
    SInt32 failure;               // the code of an error a reply reported
    UInt32 generation;            // changes when a search ends
};

static void __CFNetServiceEnd(struct __CFNetService *service);

static __CFNetServiceClient *__CFNetServiceClientCreate(void *callback, const CFNetServiceClientContext *context) {
    __CFNetServiceClient *client = malloc(sizeof(*client));
    if (client != NULL) {
        client->references = 1;
        client->callback = callback;
        client->context = *context;
        if (client->context.info != NULL && client->context.retain != NULL) {
            client->context.info = (void *)client->context.retain(client->context.info);
        }
    }
    return client;
}

static void __CFNetServiceClientDrop(__CFNetServiceClient *client) {
    if (client != NULL && OSAtomicDecrement32(&client->references) == 0) {
        if (client->context.info != NULL && client->context.release != NULL) {
            client->context.release(client->context.info);
        }
        free(client);
    }
}

static void __CFNetServiceDeallocate(CFTypeRef cf) {
    struct __CFNetService *service = (struct __CFNetService *)cf;
    __CFNetServiceForgetObject((__CFNetServiceObject *)service);
    __CFNetServiceEnd(service);
    __CFNetServiceClientDrop(service->client);
    CFTypeRef owned[] = { service->domain, service->serviceType, service->name, service->txtData,
                          service->targetHost, service->addresses, service->loops };
    for (size_t i = 0; i < sizeof(owned) / sizeof(owned[0]); i++) {
        if (owned[i] != NULL) {
            CFRelease(owned[i]);
        }
    }
    pthread_mutex_destroy(&service->lock);
}

static void __CFNetServiceMonitorDeallocate(CFTypeRef cf) {
    struct __CFNetServiceMonitor *monitor = (struct __CFNetServiceMonitor *)cf;
}

static void __CFNetServiceBrowserInvalidate(struct __CFNetServiceBrowser *browser);

static void __CFNetServiceBrowserDeallocate(CFTypeRef cf) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)cf;
    __CFNetServiceForgetObject((__CFNetServiceObject *)browser);
    __CFNetServiceBrowserInvalidate(browser);
    if (browser->loops != NULL) {
        CFRelease(browser->loops);
    }
    if (browser->notifySource != NULL) {
        CFRunLoopSourceInvalidate(browser->notifySource);
        CFRelease(browser->notifySource);
    }
    CFTypeRef owned[] = { browser->interfaces, browser->ended, browser->reports, browser->reportFlags };
    for (size_t i = 0; i < sizeof(owned) / sizeof(owned[0]); i++) {
        if (owned[i] != NULL) {
            CFRelease(owned[i]);
        }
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
    if (service == NULL) {
        return NULL;
    }
    memset((char *)service + sizeof(CFRuntimeBase), 0, sizeof(*service) - sizeof(CFRuntimeBase));
    pthread_mutex_init(&service->lock, NULL);
    __CFNetServiceRegisterObject((__CFNetServiceObject *)service);
    service->addresses = CFArrayCreateMutable(alloc, 0, &kCFTypeArrayCallBacks);
    service->loops = CFArrayCreateMutable(alloc, 0, &kCFTypeArrayCallBacks);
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
    struct __CFNetService *original = (struct __CFNetService *)service;
    pthread_mutex_lock(&original->lock);
    struct __CFNetService *copy = (struct __CFNetService *)CFNetServiceCreate(alloc, original->domain, original->serviceType,
                                                                              original->name, original->port);
    if (copy != NULL) {
        copy->txtData = original->txtData != NULL ? CFDataCreateCopy(alloc, original->txtData) : NULL;
        copy->targetHost = original->targetHost != NULL ? CFStringCreateCopy(alloc, original->targetHost) : NULL;
        CFArrayAppendArray(copy->addresses, original->addresses, CFRangeMake(0, CFArrayGetCount(original->addresses)));
    }
    pthread_mutex_unlock(&original->lock);
    return copy;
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

#define BUFSIZE 256
#define kServiceSyncMode CFSTR("CFNetServiceSynchronousMode")
#define kServiceMaxAddresses 64      // the network chooses how many there are
#define kServiceMaxSetTXTLength 1450 // what CFNetServiceSetTXTData is documented to take

static void __CFNetServiceSetError(CFStreamError *error, CFIndex code) {
    if (error != NULL) {
        error->domain = kCFStreamErrorDomainNetServices;
        error->error = (SInt32)code;
    }
}

// CFNetwork.c has this mapping too, but only with DNS_SD_SUPPORT, which this build does not set
static SInt32 __CFNetServiceErrorCode(DNSServiceErrorType error) {
    switch (error) {
    case kDNSServiceErr_NameConflict:
        return kCFNetServicesErrorCollision;
    case kDNSServiceErr_BadParam:
        return kCFNetServicesErrorBadArgument;
    default:
        return kCFNetServicesErrorUnknown;
    }
}

// Keeps the reason for the call that is waiting for it
static void __CFNetServiceFail(struct __CFNetService *service, CFIndex code) {
    if (service->call != NULL) {
        __CFNetServiceSetError(&service->call->error, code);
    }
}

// Names come from the network and need not be UTF-8: Latin-1 takes any bytes, so there is always a string
static CFStringRef __CFNetServiceString(const char *bytes) {
    if (bytes == NULL) {
        return NULL;
    }
    CFStringRef string = CFStringCreateWithCString(NULL, bytes, kCFStringEncodingUTF8);
    return string != NULL ? string : CFStringCreateWithCString(NULL, bytes, kCFStringEncodingISOLatin1);
}

// Takes over value. The old one may still be in use by the caller of a getter, so it lives until the pool drains.
static void __CFNetServiceReplace(CFTypeRef *slot, CFTypeRef value) {
    if (*slot != NULL) {
        CFAutorelease(*slot);
    }
    *slot = value;
}

static void __CFNetServiceCloseConnection(struct __CFNetService *service) {
    if (service->source != NULL) {
        if (service->call != NULL && service->call->syncLoop != NULL) {
            CFRunLoopRemoveSource(service->call->syncLoop, service->source, kServiceSyncMode);
        }
        for (CFIndex i = 0; i + 1 < CFArrayGetCount(service->loops); i += 2) {
            CFRunLoopRemoveSource((CFRunLoopRef)CFArrayGetValueAtIndex(service->loops, i), service->source,
                                  (CFStringRef)CFArrayGetValueAtIndex(service->loops, i + 1));
        }
        CFRelease(service->source);
        service->source = NULL;
    }
    if (service->socket != NULL) {
        CFSocketInvalidate(service->socket);
        CFRelease(service->socket);
        service->socket = NULL;
    }
    if (service->ref != NULL) {
        DNSServiceRefDeallocate(service->ref);
        service->ref = NULL;
    }
}

// Ends the registration or resolution, if any; nothing is told about it afterwards. Called with the lock held.
static void __CFNetServiceEnd(struct __CFNetService *service) {
    if (service->operation == kServiceIdle) {
        return;
    }
    __CFNetServiceCloseConnection(service);
    if (service->timer != NULL) {
        CFRunLoopTimerInvalidate(service->timer);
        CFRelease(service->timer);
        service->timer = NULL;
    }
    service->operation = kServiceIdle;
    service->generation++;
    service->newAddresses = 0;
    service->published = service->newlyPublished = service->replied = false;
    service->failure = 0;
    service->call = NULL;
    _CFNetServiceMulticastRelinquish();
}

// Calls the client, or the event handler of Foundation, unless the operation it is about was cancelled. Not with the
// lock held, the client may call back into the service.
static void __CFNetServiceNotify(struct __CFNetService *service, UInt32 generation, CFIndex event, SInt32 code) {
    if (__CFNetServiceIsAbandoned(service)) {
        return;
    }
    pthread_mutex_lock(&service->lock);
    __CFNetServiceClient *client = service->client;
    _CFNetServiceEventCallBack eventCallback = service->eventCallback;
    if (generation != service->generation || client == NULL) {
        pthread_mutex_unlock(&service->lock);
        return;
    }
    // The client may replace its context while it is being called: this keeps the old one until the call returns
    OSAtomicIncrement32(&client->references);
    pthread_mutex_unlock(&service->lock);
    if (event != 0) {
        if (eventCallback != NULL) {
            eventCallback(service, event, client->context.info);
        }
    } else {
        CFStreamError error = { code != 0 ? kCFStreamErrorDomainNetServices : 0, code };
        client->callback(service, &error, client->context.info);
    }
    __CFNetServiceClientDrop(client);
}

static void _CFNetServiceRegistered(DNSServiceRef sdRef, DNSServiceFlags flags, DNSServiceErrorType errorCode, const char *name, const char *regtype, const char *domain, void *context) {
    struct __CFNetService *service = (struct __CFNetService *)context;
    if (errorCode != kDNSServiceErr_NoError) {
        service->failure = __CFNetServiceErrorCode(errorCode);
    } else if (flags & kDNSServiceFlagsAdd) {
        // The name differs from the one asked for after a clash
        CFStringRef registeredName = __CFNetServiceString(name);
        if (registeredName != NULL) {
            __CFNetServiceReplace((CFTypeRef *)&service->name, registeredName);
        }
        if (!service->published) {
            service->published = service->newlyPublished = true;
        }
    }
}

static void _CFNetServiceAddressed(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                                   const char *hostname, const struct sockaddr *address, uint32_t ttl, void *context) {
    struct __CFNetService *service = (struct __CFNetService *)context;
    if (errorCode == kDNSServiceErr_NoSuchRecord) {
        return; // no address of one of the two families
    }
    if (errorCode != kDNSServiceErr_NoError) {
        service->failure = __CFNetServiceErrorCode(errorCode);
        return;
    }
    if (!(flags & kDNSServiceFlagsAdd) || address == NULL || CFArrayGetCount(service->addresses) >= kServiceMaxAddresses) {
        return;
    }
    // The addresses carry the port of the service, ready for connect()
    union { struct sockaddr_in v4; struct sockaddr_in6 v6; } copy;
    size_t length;
    memset(&copy, 0, sizeof(copy));
    if (address->sa_family == AF_INET) {
        length = sizeof(copy.v4);
        memcpy(&copy.v4, address, length);
        copy.v4.sin_len = length;
        copy.v4.sin_port = htons(service->port);
    } else if (address->sa_family == AF_INET6) {
        length = sizeof(copy.v6);
        memcpy(&copy.v6, address, length);
        copy.v6.sin6_len = length;
        copy.v6.sin6_port = htons(service->port);
        if (IN6_IS_ADDR_LINKLOCAL(&copy.v6.sin6_addr) && copy.v6.sin6_scope_id == 0) {
            copy.v6.sin6_scope_id = interfaceIndex;
        }
    } else {
        return;
    }
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)&copy, length);
    if (data == NULL) {
        return;
    }
    if (!CFArrayContainsValue(service->addresses, CFRangeMake(0, CFArrayGetCount(service->addresses)), data)) {
        CFArrayAppendValue(service->addresses, data);
        service->newAddresses++;
    }
    CFRelease(data);
}

static void _CFNetServiceResolved(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                                  const char *fullname, const char *hosttarget, uint16_t port, uint16_t txtLen,
                                  const unsigned char *txtRecord, void *context) {
    struct __CFNetService *service = (struct __CFNetService *)context;
    if (service->replied) {
        return; // the first interface that answers is enough
    }
    CFStringRef host = errorCode == kDNSServiceErr_NoError ? __CFNetServiceString(hosttarget) : NULL;
    if (host == NULL) {
        service->failure = __CFNetServiceErrorCode(errorCode);
        return;
    }
    __CFNetServiceReplace((CFTypeRef *)&service->targetHost, host);
    __CFNetServiceReplace((CFTypeRef *)&service->txtData, CFDataCreate(NULL, txtRecord, txtRecord != NULL ? txtLen : 0));
    service->port = ntohs(port);
    service->replied = true;
    service->replyInterface = interfaceIndex;
}

static void __CFNetServiceSocketReady(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *info);

static void __CFNetServiceAddSource(struct __CFNetService *service, CFRunLoopRef loop, CFStringRef mode) {
    CFRunLoopAddSource(loop, service->source, mode);
    CFRunLoopWakeUp(loop);
}

// Makes the socket of the DNS-SD connection a source of the run loops of the service. Called with the lock held.
static Boolean __CFNetServiceWatch(struct __CFNetService *service) {
    int fd = DNSServiceRefSockFD(service->ref);
    CFSocketContext context = { 0, service->identifier, NULL, NULL, NULL };
    if (fd >= 0) {
        service->socket = CFSocketCreateWithNative(NULL, fd, kCFSocketReadCallBack, __CFNetServiceSocketReady, &context);
    }
    if (service->socket == NULL) {
        return false;
    }
    // The descriptor belongs to the DNS-SD connection
    CFSocketSetSocketFlags(service->socket, CFSocketGetSocketFlags(service->socket) & ~kCFSocketCloseOnInvalidate);
    service->source = CFSocketCreateRunLoopSource(NULL, service->socket, 0);
    if (service->source == NULL) {
        return false;
    }
    if (service->call != NULL && service->call->syncLoop != NULL) {
        __CFNetServiceAddSource(service, service->call->syncLoop, kServiceSyncMode);
    }
    for (CFIndex i = 0; i + 1 < CFArrayGetCount(service->loops); i += 2) {
        __CFNetServiceAddSource(service, (CFRunLoopRef)CFArrayGetValueAtIndex(service->loops, i),
                                (CFStringRef)CFArrayGetValueAtIndex(service->loops, i + 1));
    }
    return true;
}

// Tells the client what the replies that were just read amount to. A synchronous call has no callbacks.
static void __CFNetServiceDeliver(struct __CFNetService *service) {
    pthread_mutex_lock(&service->lock);
    Boolean synchronous = service->call != NULL;
    CFIndex addresses = service->newAddresses;
    Boolean published = service->newlyPublished;
    SInt32 failure = service->failure;
    UInt32 generation = service->generation;
    service->newAddresses = 0;
    service->newlyPublished = false;
    service->failure = 0;
    pthread_mutex_unlock(&service->lock);
    if (!synchronous) {
        for (CFIndex i = 0; i < addresses; i++) {
            __CFNetServiceNotify(service, generation, 0, 0); // once for each address
        }
        if (published) {
            __CFNetServiceNotify(service, generation, _kCFNetServiceEventRegistered, 0);
        }
    }
    if (failure == 0) {
        return;
    }
    pthread_mutex_lock(&service->lock);
    Boolean current = generation == service->generation;
    if (current) {
        __CFNetServiceFail(service, failure);
        __CFNetServiceEnd(service);
        generation = service->generation;
    }
    pthread_mutex_unlock(&service->lock);
    if (current && !synchronous) {
        __CFNetServiceNotify(service, generation, 0, failure);
    }
}

static void __CFNetServiceSocketReady(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *info) {
    struct __CFNetService *service = (struct __CFNetService *)__CFNetServiceFindObject(info);
    if (service == NULL) {
        return;
    }
    pthread_mutex_lock(&service->lock);
    // The replies only record what they say; the client is called once the connection is no longer in use
    if (service->ref != NULL && service->socket == socket) {
        if (DNSServiceProcessResult(service->ref) != kDNSServiceErr_NoError) {
            service->failure = kCFNetServicesErrorUnknown;
        } else if (service->replied && service->addressQuery == false) {
            // The host is known: ask for its addresses
            __CFNetServiceCloseConnection(service);
            service->addressQuery = true;
            char host[kDNSServiceMaxDomainName];
            if (!CFStringGetCString(service->targetHost, host, sizeof(host), kCFStringEncodingUTF8)
                || DNSServiceGetAddrInfo(&service->ref, 0, service->replyInterface, 0, host, _CFNetServiceAddressed, service) != kDNSServiceErr_NoError
                || !__CFNetServiceWatch(service)) {
                service->failure = kCFNetServicesErrorUnknown;
            }
        }
    }
    pthread_mutex_unlock(&service->lock);
    __CFNetServiceDeliver(service);
    __CFNetServiceUnhold(service);
}

// The time for a resolution is up: a failure if it found nothing, otherwise it is simply over
static void __CFNetServiceTimedOut(CFRunLoopTimerRef timer, void *info) {
    struct __CFNetService *service = (struct __CFNetService *)__CFNetServiceFindObject(info);
    if (service == NULL) {
        return;
    }
    pthread_mutex_lock(&service->lock);
    if (service->timer != timer) {
        pthread_mutex_unlock(&service->lock);
        __CFNetServiceUnhold(service);
        return;
    }
    Boolean found = CFArrayGetCount(service->addresses) > 0;
    Boolean synchronous = service->call != NULL;
    if (!found) {
        __CFNetServiceFail(service, kCFNetServicesErrorTimeout);
    }
    __CFNetServiceEnd(service);
    UInt32 generation = service->generation;
    pthread_mutex_unlock(&service->lock);
    if (!synchronous) {
        __CFNetServiceNotify(service, generation, found ? _kCFNetServiceEventResolveFinished : 0,
                             found ? 0 : kCFNetServicesErrorTimeout);
    }
    __CFNetServiceUnhold(service);
}

// Takes the lock and begins an operation, unless one is running. Without a run loop the operation is synchronous.
static Boolean __CFNetServiceBegin(struct __CFNetService *service, int operation, __CFNetServiceCall *call, CFStreamError *error) {
    pthread_mutex_lock(&service->lock);
    if (service->operation != kServiceIdle) {
        pthread_mutex_unlock(&service->lock);
        __CFNetServiceSetError(error, kCFNetServicesErrorInProgress);
        return false;
    }
    service->operation = operation;
    service->addressQuery = false;
    memset(call, 0, sizeof(*call));
    call->syncLoop = CFArrayGetCount(service->loops) == 0 ? CFRunLoopGetCurrent() : NULL;
    service->call = call;
    _CFNetServiceMulticastAquire();
    return true;
}

// Watches the connection that was just opened and, if synchronous, runs it to its end. Releases the lock.
static Boolean __CFNetServiceRun(struct __CFNetService *service, __CFNetServiceCall *call, CFStreamError *error) {
    Boolean started = service->ref != NULL && __CFNetServiceWatch(service);
    if (!started) {
        __CFNetServiceFail(service, service->failure != 0 ? service->failure : kCFNetServicesErrorUnknown);
        __CFNetServiceEnd(service);
    }
    Boolean result = started;
    if (started && call->syncLoop == NULL) {
        service->call = NULL; // the call returns, its record with it
    } else if (started) {
        UInt32 generation = service->generation;
        __CFNetServiceHold(service);
        while (generation == service->generation
               && !(service->operation == kServiceResolving && CFArrayGetCount(service->addresses) > 0)) {
            pthread_mutex_unlock(&service->lock);
            CFRunLoopRunInMode(kServiceSyncMode, 0.5, true);
            pthread_mutex_lock(&service->lock);
        }
        // Another generation means that this call was ended; what runs now, if anything, is not ours
        result = generation == service->generation;
        if (result) {
            __CFNetServiceEnd(service);
        }
    }
    pthread_mutex_unlock(&service->lock);
    if (started && call->syncLoop != NULL) {
        __CFNetServiceUnhold(service);
    }
    if (!result && error != NULL) {
        *error = call->error;
    }
    return result;
}

static Boolean __CFNetServiceCString(CFStringRef string, char *buffer, size_t size) {
    return string != NULL && CFStringGetCString(string, buffer, size, kCFStringEncodingUTF8);
}

Boolean CFNetServiceRegisterWithOptions(CFNetServiceRef theService, CFOptionFlags options, CFStreamError *error) {
    char name[BUFSIZE] = "";
    char type[BUFSIZE];
    char domain[kDNSServiceMaxDomainName] = "";

    __CFNetServiceCall call;
    if (!__CFNetServiceBegin(theService, kServiceRegistering, &call, error)) {
        return false;
    }
    // Without a name or a domain the daemon chooses one
    if (!__CFNetServiceCString(theService->serviceType, type, sizeof(type))
        || (theService->name != NULL && !__CFNetServiceCString(theService->name, name, sizeof(name)))
        || (theService->domain != NULL && !__CFNetServiceCString(theService->domain, domain, sizeof(domain)))
        || theService->port > UINT16_MAX) {
        theService->failure = kCFNetServicesErrorBadArgument;
    } else {
        const void *txt = theService->txtData != NULL ? CFDataGetBytePtr(theService->txtData) : NULL;
        uint16_t txtLength = theService->txtData != NULL ? (uint16_t)CFDataGetLength(theService->txtData) : 0;
        DNSServiceFlags flags = (options & kCFNetServiceFlagNoAutoRename) ? kDNSServiceFlagsNoAutoRename : 0;
        DNSServiceErrorType err = DNSServiceRegister(&theService->ref, flags, kDNSServiceInterfaceIndexAny, name, type,
                                                     domain[0] != '\0' ? domain : NULL, NULL, htons((uint16_t)theService->port),
                                                     txtLength, txt, &_CFNetServiceRegistered, theService);
        if (err != kDNSServiceErr_NoError) {
            theService->ref = NULL;
            theService->failure = __CFNetServiceErrorCode(err);
        }
    }
    return __CFNetServiceRun(theService, &call, error);
}

Boolean CFNetServiceResolveWithTimeout(CFNetServiceRef theService, CFTimeInterval timeout, CFStreamError *error) {
    char name[BUFSIZE];
    char type[BUFSIZE];
    char domain[kDNSServiceMaxDomainName];

    __CFNetServiceCall call;
    if (!__CFNetServiceBegin(theService, kServiceResolving, &call, error)) {
        return false;
    }
    CFArrayRemoveAllValues(theService->addresses);
    if (!__CFNetServiceCString(theService->name, name, sizeof(name))
        || !__CFNetServiceCString(theService->serviceType, type, sizeof(type))
        || !__CFNetServiceCString(theService->domain, domain, sizeof(domain))) {
        theService->failure = kCFNetServicesErrorBadArgument;
    } else {
        DNSServiceErrorType err = DNSServiceResolve(&theService->ref, 0, kDNSServiceInterfaceIndexAny, name, type, domain,
                                                    &_CFNetServiceResolved, theService);
        if (err != kDNSServiceErr_NoError) {
            theService->ref = NULL;
            theService->failure = __CFNetServiceErrorCode(err);
        }
    }
    if (theService->ref != NULL && timeout > 0) {
        CFRunLoopTimerContext context = { 0, theService->identifier, NULL, NULL, NULL };
        theService->timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + timeout, 0, 0, 0, __CFNetServiceTimedOut, &context);
        if (theService->timer != NULL && call.syncLoop != NULL) {
            CFRunLoopAddTimer(call.syncLoop, theService->timer, kServiceSyncMode);
        }
        for (CFIndex i = 0; theService->timer != NULL && i + 1 < CFArrayGetCount(theService->loops); i += 2) {
            CFRunLoopAddTimer((CFRunLoopRef)CFArrayGetValueAtIndex(theService->loops, i), theService->timer,
                              (CFStringRef)CFArrayGetValueAtIndex(theService->loops, i + 1));
        }
    }
    return __CFNetServiceRun(theService, &call, error);
}

void CFNetServiceCancel(CFNetServiceRef theService) {
    pthread_mutex_lock(&theService->lock);
    if (theService->operation != kServiceIdle) {
        CFRunLoopRef syncLoop = theService->call != NULL ? theService->call->syncLoop : NULL;
        __CFNetServiceFail(theService, kCFNetServicesErrorCancel);
        __CFNetServiceEnd(theService);
        if (syncLoop != NULL) {
            CFRunLoopWakeUp(syncLoop);
        }
    } else {
        theService->generation++; // nothing that is still to be told survives a cancel
    }
    pthread_mutex_unlock(&theService->lock);
}

CFStringRef CFNetServiceGetTargetHost(CFNetServiceRef theService) {
    return theService->targetHost;
}

SInt32 CFNetServiceGetPortNumber(CFNetServiceRef theService) {
    return (SInt32)theService->port;
}

CFArrayRef CFNetServiceGetAddressing(CFNetServiceRef theService) {
    return CFArrayGetCount(theService->addresses) > 0 ? theService->addresses : NULL;
}

CFDataRef CFNetServiceGetTXTData(CFNetServiceRef theService) {
    return theService->txtData;
}

// A TXT record is a run of strings, each after a byte with its length
static Boolean __CFNetServiceTXTIsValid(const UInt8 *bytes, CFIndex length) {
    CFIndex i = 0;
    while (i < length) {
        i += 1 + bytes[i];
    }
    return i == length;
}

Boolean CFNetServiceSetTXTData(CFNetServiceRef theService, CFDataRef txtRecord) {
    CFIndex length = txtRecord != NULL ? CFDataGetLength(txtRecord) : 0;
    if (txtRecord == NULL || length > kServiceMaxSetTXTLength || !__CFNetServiceTXTIsValid(CFDataGetBytePtr(txtRecord), length)) {
        return false;
    }
    pthread_mutex_lock(&theService->lock);
    Boolean set = theService->operation != kServiceResolving;
    if (set && theService->ref != NULL) {
        const void *bytes = length > 0 ? (const void *)CFDataGetBytePtr(txtRecord) : "";
        set = DNSServiceUpdateRecord(theService->ref, NULL, 0, length > 0 ? (uint16_t)length : 1, bytes, 0) == kDNSServiceErr_NoError;
    }
    if (set) {
        __CFNetServiceReplace((CFTypeRef *)&theService->txtData, CFDataCreateCopy(NULL, txtRecord));
    }
    pthread_mutex_unlock(&theService->lock);
    return set;
}

// RFC 6763 6.4: a key is one or more printable ASCII characters other than '='
static Boolean __CFNetServiceTXTKeyIsValid(const UInt8 *bytes, CFIndex length) {
    for (CFIndex i = 0; i < length; i++) {
        if (bytes[i] < 0x20 || bytes[i] > 0x7e || bytes[i] == '=') {
            return false;
        }
    }
    return length > 0;
}

CFDictionaryRef CFNetServiceCreateDictionaryWithTXTData(CFAllocatorRef alloc, CFDataRef txtRecord) {
    CFIndex length = txtRecord != NULL ? CFDataGetLength(txtRecord) : 0;
    // QUIRK: a zero-length record gives NULL, a truncated one an empty dictionary, and a key without '=' has
    // kCFNull as its value. Black-box observation, macOS 26.7.3. Test: tests/cfnetservice-txt-record.c
    if (length == 0 || length > UINT16_MAX) {
        return NULL;
    }
    const UInt8 *bytes = CFDataGetBytePtr(txtRecord);
    CFMutableDictionaryRef dictionary = CFDictionaryCreateMutable(alloc, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!__CFNetServiceTXTIsValid(bytes, length)) {
        return dictionary;
    }
    CFMutableSetRef seen = CFSetCreateMutable(alloc, 0, &kCFTypeSetCallBacks);
    for (CFIndex i = 0; i < length; i += 1 + bytes[i]) {
        const UInt8 *string = bytes + i + 1;
        const UInt8 *equals = memchr(string, '=', bytes[i]);
        CFIndex keyLength = equals != NULL ? equals - string : bytes[i];
        if (!__CFNetServiceTXTKeyIsValid(string, keyLength)) {
            continue;
        }
        // Case is ignored in keys, and only the first occurrence of one counts
        UInt8 lower[255];
        for (CFIndex j = 0; j < keyLength; j++) {
            lower[j] = (string[j] >= 'A' && string[j] <= 'Z') ? string[j] + ('a' - 'A') : string[j];
        }
        CFStringRef folded = CFStringCreateWithBytes(alloc, lower, keyLength, kCFStringEncodingASCII, false);
        if (!CFSetContainsValue(seen, folded)) {
            CFSetAddValue(seen, folded);
            CFStringRef key = CFStringCreateWithBytes(alloc, string, keyLength, kCFStringEncodingASCII, false);
            CFTypeRef value = equals != NULL ? (CFTypeRef)CFDataCreate(alloc, equals + 1, bytes[i] - keyLength - 1) : CFRetain(kCFNull);
            CFDictionarySetValue(dictionary, key, value);
            CFRelease(key);
            CFRelease(value);
        }
        CFRelease(folded);
    }
    CFRelease(seen);
    return dictionary;
}

// Appends "key=value" with its length byte; false for what a TXT record cannot hold
static Boolean __CFNetServiceTXTAppend(CFMutableDataRef record, CFTypeRef key, CFTypeRef value) {
    UInt8 string[256];
    CFIndex keyLength = 0;
    if (CFGetTypeID(key) != CFStringGetTypeID()
        || CFStringGetBytes(key, CFRangeMake(0, CFStringGetLength(key)), kCFStringEncodingASCII, 0, false,
                            string, 254, &keyLength) != CFStringGetLength(key)
        || !__CFNetServiceTXTKeyIsValid(string, keyLength)) {
        return false;
    }
    // QUIRK: kCFNull writes the key alone (macOS 26.7.3). Test: tests/cfnetservice-txt-record.c
    if (value == kCFNull) {
        UInt8 length = (UInt8)keyLength;
        CFDataAppendBytes(record, &length, 1);
        CFDataAppendBytes(record, string, keyLength);
        return true;
    }
    CFDataRef data = NULL;
    if (CFGetTypeID(value) == CFDataGetTypeID()) {
        data = CFRetain(value);
    } else if (CFGetTypeID(value) == CFStringGetTypeID()) {
        data = CFStringCreateExternalRepresentation(NULL, value, kCFStringEncodingUTF8, 0);
    }
    if (data == NULL) {
        return false;
    }
    CFIndex valueLength = CFDataGetLength(data);
    Boolean fits = keyLength + 1 + valueLength <= 255;
    if (fits) {
        string[keyLength] = '=';
        memcpy(string + keyLength + 1, CFDataGetBytePtr(data), valueLength);
        UInt8 length = (UInt8)(keyLength + 1 + valueLength);
        CFDataAppendBytes(record, &length, 1);
        CFDataAppendBytes(record, string, length);
    }
    CFRelease(data);
    return fits;
}

CFDataRef CFNetServiceCreateTXTDataWithDictionary(CFAllocatorRef alloc, CFDictionaryRef keyValuePairs) {
    // QUIRK: no data for an empty dictionary (macOS 26.7.3). Test: tests/cfnetservice-txt-record.c
    if (keyValuePairs == NULL || CFDictionaryGetCount(keyValuePairs) == 0) {
        return NULL;
    }
    CFIndex count = CFDictionaryGetCount(keyValuePairs);
    const void **keys = count > 0 ? malloc(2 * count * sizeof(*keys)) : NULL;
    if (count > 0 && keys == NULL) {
        return NULL;
    }
    if (count > 0) {
        CFDictionaryGetKeysAndValues(keyValuePairs, keys, keys + count);
    }
    CFMutableDataRef record = CFDataCreateMutable(alloc, 0);
    Boolean valid = true;
    for (CFIndex i = 0; valid && i < count; i++) {
        valid = __CFNetServiceTXTAppend(record, keys[i], keys[count + i]);
    }
    free(keys);
    if (!valid || CFDataGetLength(record) > UINT16_MAX) {
        CFRelease(record);
        return NULL;
    }
    return record;
}

Boolean CFNetServiceSetClient(CFNetServiceRef theService, CFNetServiceClientCallBack clientCB, CFNetServiceClientContext *clientContext) {
    __CFNetServiceClient *client = NULL;
    if (clientCB != NULL) {
        if (clientContext == NULL || (client = __CFNetServiceClientCreate((void *)clientCB, clientContext)) == NULL) {
            return false;
        }
    }
    pthread_mutex_lock(&theService->lock);
    __CFNetServiceClient *old = theService->client;
    theService->client = client;
    theService->eventCallback = NULL;
    pthread_mutex_unlock(&theService->lock);
    __CFNetServiceClientDrop(old);
    return true;
}

void _CFNetServiceSetEventCallBack(CFNetServiceRef theService, _CFNetServiceEventCallBack callback) {
    pthread_mutex_lock(&theService->lock);
    theService->eventCallback = callback;
    pthread_mutex_unlock(&theService->lock);
}

void CFNetServiceScheduleWithRunLoop(CFNetServiceRef theService, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    if (runLoop == NULL || runLoopMode == NULL) {
        return;
    }
    pthread_mutex_lock(&theService->lock);
    CFArrayAppendValue(theService->loops, runLoop);
    CFArrayAppendValue(theService->loops, runLoopMode);
    if (theService->source != NULL) {
        CFRunLoopAddSource(runLoop, theService->source, runLoopMode);
    }
    if (theService->timer != NULL) {
        CFRunLoopAddTimer(runLoop, theService->timer, runLoopMode);
    }
    CFRunLoopWakeUp(runLoop);
    pthread_mutex_unlock(&theService->lock);
}

void CFNetServiceUnscheduleFromRunLoop(CFNetServiceRef theService, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    if (runLoop == NULL || runLoopMode == NULL) {
        return;
    }
    pthread_mutex_lock(&theService->lock);
    for (CFIndex i = 0; i + 1 < CFArrayGetCount(theService->loops); i += 2) {
        if (CFArrayGetValueAtIndex(theService->loops, i) == runLoop && CFEqual(CFArrayGetValueAtIndex(theService->loops, i + 1), runLoopMode)) {
            if (theService->source != NULL) {
                CFRunLoopRemoveSource(runLoop, theService->source, runLoopMode);
            }
            if (theService->timer != NULL) {
                CFRunLoopRemoveTimer(runLoop, theService->timer, runLoopMode);
            }
            CFArrayRemoveValueAtIndex(theService->loops, i + 1);
            CFArrayRemoveValueAtIndex(theService->loops, i);
            break;
        }
    }
    pthread_mutex_unlock(&theService->lock);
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

static inline Boolean _CFUTF8String(const char **str, char *buffer, size_t sz, CFStringRef string) {
    *str = NULL;
    if (string == NULL) {
        return true;
    }
    if (!CFStringGetCString(string, buffer, sz, kCFStringEncodingUTF8)) {
        return false;
    }
    *str = buffer;
    return true;
}

// Calls the client of the browser (not with the lock held, the client may call back into the browser)
static void __CFNetServiceBrowserNotify(struct __CFNetServiceBrowser *browser, CFOptionFlags flags, CFTypeRef what, CFStreamError *error) {
    pthread_mutex_lock(&browser->lock);
    __CFNetServiceClient *client = browser->client;
    if (client != NULL) {
        OSAtomicIncrement32(&client->references); // another thread may invalidate the browser during the call
    }
    pthread_mutex_unlock(&browser->lock);
    if (client != NULL && !__CFNetServiceIsAbandoned(browser)) {
        __CFNetServiceHold(browser);
        ((CFNetServiceBrowserClientCallBack)client->callback)(browser, flags, what, error, client->context.info);
        __CFNetServiceUnhold(browser);
    }
    __CFNetServiceClientDrop(client);
}

// A search that was stopped is told to the client once, from the run loop the browser is scheduled on
static void __CFNetServiceBrowserEnded(void *info) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)__CFNetServiceFindObject(info);
    if (browser == NULL) {
        return;
    }
    pthread_mutex_lock(&browser->lock);
    while (!browser->invalid && CFDataGetLength(browser->ended) > 0) {
        CFStreamError stopError;
        memcpy(&stopError, CFDataGetBytePtr(browser->ended), sizeof(stopError));
        CFDataDeleteBytes(browser->ended, CFRangeMake(0, sizeof(stopError)));
        pthread_mutex_unlock(&browser->lock);
        __CFNetServiceBrowserNotify(browser, 0, NULL, &stopError);
        pthread_mutex_lock(&browser->lock);
    }
    pthread_mutex_unlock(&browser->lock);
    __CFNetServiceUnhold(browser);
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
    browser->generation++;
    CFDictionaryRemoveAllValues(browser->interfaces);
    CFArrayRemoveAllValues(browser->reports); // pending results are discarded
    CFDataSetLength(browser->reportFlags, 0);
    browser->moreReplies = false;
    browser->failure = 0;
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
    CFDataSetLength(browser->ended, 0);
    __CFNetServiceBrowserEndSearch(browser);
    __CFNetServiceBrowserRemoveSource(browser, browser->notifySource);
    __CFNetServiceBrowserWake(browser);
    if (browser->loops != NULL) {
        CFArrayRemoveAllValues(browser->loops);
    }
    __CFNetServiceClient *client = browser->client;
    browser->client = NULL;
    pthread_mutex_unlock(&browser->lock);
    __CFNetServiceClientDrop(client);
}

// Records a report for the client. Called with the lock held.
static void __CFNetServiceBrowserReport(struct __CFNetServiceBrowser *browser, CFTypeRef what, CFOptionFlags flags) {
    CFArrayAppendValue(browser->reports, what);
    CFDataAppendBytes(browser->reportFlags, (const UInt8 *)&flags, sizeof(flags));
}

// Tells the client what was recorded. While another reply is announced, the last report waits: only then is it known
// whether more is coming.
static void __CFNetServiceBrowserDeliver(struct __CFNetServiceBrowser *browser) {
    pthread_mutex_lock(&browser->lock);
    UInt32 generation = browser->generation;
    while (generation == browser->generation && CFArrayGetCount(browser->reports) > (browser->moreReplies ? 1 : 0)) {
        CFTypeRef what = CFRetain(CFArrayGetValueAtIndex(browser->reports, 0));
        CFOptionFlags flags;
        memcpy(&flags, CFDataGetBytePtr(browser->reportFlags), sizeof(flags));
        CFArrayRemoveValueAtIndex(browser->reports, 0);
        CFDataDeleteBytes(browser->reportFlags, CFRangeMake(0, sizeof(flags)));
        if (CFArrayGetCount(browser->reports) > 0) {
            flags |= kCFNetServiceFlagMoreComing;
        }
        pthread_mutex_unlock(&browser->lock);
        CFStreamError error = { 0, 0 };
        __CFNetServiceBrowserNotify(browser, flags, what, &error);
        CFRelease(what);
        pthread_mutex_lock(&browser->lock);
    }
    pthread_mutex_unlock(&browser->lock);
}

static void __CFNetServiceBrowserSocketReady(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *info) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)__CFNetServiceFindObject(info);
    if (browser == NULL) {
        return;
    }
    pthread_mutex_lock(&browser->lock);
    SInt32 failure = 0;
    if (browser->search != NULL && browser->searchSocket == socket) {
        DNSServiceErrorType dnsError = DNSServiceProcessResult(browser->search);
        failure = dnsError != kDNSServiceErr_NoError ? __CFNetServiceErrorCode(dnsError) : browser->failure;
    }
    UInt32 generation = browser->generation;
    if (failure != 0) {
        browser->moreReplies = false; // nothing more comes: what was found is told first
    }
    pthread_mutex_unlock(&browser->lock);
    __CFNetServiceBrowserDeliver(browser);
    if (failure != 0 && generation == browser->generation) {
        // A failed search is over: its socket must not stay, and the next search must be able to start
        CFStreamError error = { kCFStreamErrorDomainNetServices, failure };
        CFNetServiceBrowserStopSearch((CFNetServiceBrowserRef)browser, &error);
    }
    __CFNetServiceUnhold(browser);
}

#define kBrowserMaxServices 4096 // the network chooses how many there are

// Notes on which interface a service appeared or went; true for the first appearance and the last disappearance
static Boolean __CFNetServiceBrowserTrack(struct __CFNetServiceBrowser *browser, CFStringRef key, uint32_t interfaceIndex, Boolean add) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &interfaceIndex);
    CFMutableSetRef set = (CFMutableSetRef)CFDictionaryGetValue(browser->interfaces, key);
    Boolean report = false;
    if (add && set != NULL) {
        CFSetAddValue(set, number);
    } else if (add && CFDictionaryGetCount(browser->interfaces) < kBrowserMaxServices) {
        set = CFSetCreateMutable(NULL, 0, &kCFTypeSetCallBacks);
        CFSetAddValue(set, number);
        CFDictionarySetValue(browser->interfaces, key, set);
        CFRelease(set);
        report = true;
    } else if (!add && set != NULL) {
        CFSetRemoveValue(set, number);
        if (CFSetGetCount(set) == 0) {
            CFDictionaryRemoveValue(browser->interfaces, key);
            report = true;
        }
    }
    CFRelease(number);
    return report;
}

static void __CFNetServiceBrowserFound(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                                       const char *name, const char *regtype, const char *domain, void *context) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)context;
    if (errorCode != kDNSServiceErr_NoError) {
        browser->failure = __CFNetServiceErrorCode(errorCode); // the other arguments are undefined
        return;
    }
    browser->moreReplies = (flags & kDNSServiceFlagsMoreComing) != 0;
    Boolean add = (flags & kDNSServiceFlagsAdd) != 0;
    CFStringRef n = __CFNetServiceString(name);
    CFStringRef t = __CFNetServiceString(regtype);
    CFStringRef d = __CFNetServiceString(domain);
    if (n != NULL && t != NULL && d != NULL) {
        // The length of the name keeps the three apart
        CFStringRef key = CFStringCreateWithFormat(NULL, NULL, CFSTR("%ld:%@%@%@"), (long)CFStringGetLength(n), n, t, d);
        if (__CFNetServiceBrowserTrack(browser, key, interfaceIndex, add)) {
            CFNetServiceRef service = CFNetServiceCreate(NULL, d, t, n, (UInt32)-1); // the port is not known yet
            __CFNetServiceBrowserReport(browser, service, add ? 0 : kCFNetServiceFlagRemove);
            CFRelease(service);
        }
        CFRelease(key);
    }
    if (n != NULL) CFRelease(n);
    if (t != NULL) CFRelease(t);
    if (d != NULL) CFRelease(d);
}

static void __CFNetServiceBrowserFoundDomain(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                                             const char *replyDomain, void *context) {
    struct __CFNetServiceBrowser *browser = (struct __CFNetServiceBrowser *)context;
    if (errorCode != kDNSServiceErr_NoError) {
        browser->failure = __CFNetServiceErrorCode(errorCode);
        return;
    }
    browser->moreReplies = (flags & kDNSServiceFlagsMoreComing) != 0;
    CFOptionFlags result = kCFNetServiceFlagIsDomain;
    if (flags & kDNSServiceFlagsDefault) {
        result |= kCFNetServiceFlagIsDefault;
    }
    if (!(flags & kDNSServiceFlagsAdd)) {
        result |= kCFNetServiceFlagRemove;
    }
    CFStringRef d = __CFNetServiceString(replyDomain);
    if (d != NULL) {
        __CFNetServiceBrowserReport(browser, d, result);
        CFRelease(d);
    }
}

// Starts a search: of domains (services == NULL) or of the services of a type. Asynchronous when the browser is
// scheduled on a run loop, else the call runs the search until another thread stops it.
static Boolean __CFNetServiceBrowserSearch(struct __CFNetServiceBrowser *browser, Boolean domains, Boolean registrationDomains,
                                           CFStringRef domain, CFStringRef serviceType, CFStreamError *error) {
    char typeBuffer[BUFSIZE];
    char domainBuffer[kDNSServiceMaxDomainName];
    const char *type = NULL;
    const char *domainName = NULL;
    if (!domains && (domain == NULL || serviceType == NULL)) {
        __CFNetServiceSetError(error, kCFNetServicesErrorBadArgument);
        return false;
    }
    if (!domains && (!_CFUTF8String(&type, typeBuffer, BUFSIZE, serviceType) || !_CFUTF8String(&domainName, domainBuffer, sizeof(domainBuffer), domain))) {
        __CFNetServiceSetError(error, kCFNetServicesErrorBadArgument);
        return false;
    }

    pthread_mutex_lock(&browser->lock);
    if (browser->invalid) {
        pthread_mutex_unlock(&browser->lock);
        __CFNetServiceSetError(error, kCFNetServicesErrorInvalid);
        return false;
    }
    if (browser->searching) {
        pthread_mutex_unlock(&browser->lock);
        __CFNetServiceSetError(error, kCFNetServicesErrorInProgress);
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
        __CFNetServiceSetError(error, __CFNetServiceErrorCode(dnsError));
        return false;
    }
    browser->search = search;
    browser->searching = true;
    memset(&browser->stopError, 0, sizeof(browser->stopError));

    // The results arrive on the socket of the DNS-SD connection; without one there is nothing to wait for
    int fd = search != NULL ? DNSServiceRefSockFD(search) : -1;
    if (fd >= 0) {
        CFSocketContext context = { 0, browser->identifier, NULL, NULL, NULL };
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
    __CFNetServiceHold(browser);
    while (browser->searching && !browser->invalid) {
        pthread_mutex_unlock(&browser->lock);
        CFRunLoopRunInMode(kBrowserSyncMode, 0.5, true);
        pthread_mutex_lock(&browser->lock);
    }
    browser->syncLoop = NULL;
    CFStreamError stopError = browser->stopError;
    pthread_mutex_unlock(&browser->lock);
    __CFNetServiceUnhold(browser);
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
    __CFNetServiceRegisterObject((__CFNetServiceObject *)browser);
    browser->client = __CFNetServiceClientCreate((void *)clientCB, clientContext);
    browser->loops = CFArrayCreateMutable(alloc, 0, &kCFTypeArrayCallBacks);
    browser->interfaces = CFDictionaryCreateMutable(alloc, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    browser->ended = CFDataCreateMutable(alloc, 0);
    browser->reports = CFArrayCreateMutable(alloc, 0, &kCFTypeArrayCallBacks);
    browser->reportFlags = CFDataCreateMutable(alloc, 0);
    CFRunLoopSourceContext sourceContext;
    memset(&sourceContext, 0, sizeof(sourceContext));
    sourceContext.info = browser->identifier;
    sourceContext.perform = __CFNetServiceBrowserEnded;
    browser->notifySource = CFRunLoopSourceCreate(alloc, 0, &sourceContext);
    if (browser->loops == NULL || browser->interfaces == NULL || browser->ended == NULL || browser->reports == NULL
        || browser->reportFlags == NULL || browser->notifySource == NULL) {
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
            __CFNetServiceSetError(&browser->stopError, kCFNetServicesErrorCancel);
        }
    }
    if (__CFNetServiceBrowserEndSearch(browser) && scheduled) {
        // The client hears that the search ended from its run loop
        CFDataAppendBytes(browser->ended, (const UInt8 *)&browser->stopError, sizeof(browser->stopError));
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
    return CFNetServiceRegisterWithOptions(theService, 0, error);
}

Boolean CFNetServiceResolve(CFNetServiceRef theService, CFStreamError *error) {
    return CFNetServiceResolveWithTimeout(theService, 0, error);
}

CFStringRef CFNetServiceGetProtocolSpecificInformation(CFNetServiceRef theService) {
    return NULL;
}

void CFNetServiceSetProtocolSpecificInformation(CFNetServiceRef theService, CFStringRef theInfo) {

}
