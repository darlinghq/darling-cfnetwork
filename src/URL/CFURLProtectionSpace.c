//
//  CFURLProtectionSpace.c
//  CFNetwork
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#include "CFBase.h"
#include "CFRuntime.h"
#include "CFURLProtectionSpace.h"

struct _CFURLProtectionSpace {
    CFRuntimeBase _base;
    CFStringRef host;
    CFIndex port;
    CFURLProtectionSpaceServerType serverType;
    CFStringRef realm;
    CFURLProtectionSpaceAuthenticationSchemeType scheme;
    CFArrayRef distinguishedNames;
};

static void __CFURLProtectionSpaceDeallocate(CFTypeRef cf) {
    struct _CFURLProtectionSpace *item = (struct _CFURLProtectionSpace *)cf;
    if (item->host != NULL) {
        CFRelease(item->host);
    }
    if (item->realm != NULL) {
        CFRelease(item->realm);
    }
    if (item->distinguishedNames != NULL) {
        CFRelease(item->distinguishedNames);
    }
}

static Boolean __CFURLProtectionSpaceStringsEqual(CFStringRef a, CFStringRef b) {
    return a == b || (a != NULL && b != NULL && CFEqual(a, b));
}

// QUIRK: the default authentication scheme is equal to every scheme, so a credential stored for it is found for all
// of them and the other way round; two other schemes must be the same. The hash leaves the scheme out for that.
// Evidence: black-box observation on macOS 26.7.3 (tier 2). Test: tests/nsurlprotectionspace-equality.m.
// Known gap: NSURLProtectionSpace maps a protocol that the server types do not cover (such as "smtp") to HTTP, so
// such spaces compare equal to HTTP ones.
static Boolean __CFURLProtectionSpaceSchemesEqual(CFURLProtectionSpaceAuthenticationSchemeType a, CFURLProtectionSpaceAuthenticationSchemeType b) {
    return a == b || a == kCFURLProtectionSpaceAuthenticationSchemeDefault || b == kCFURLProtectionSpaceAuthenticationSchemeDefault;
}

static Boolean __CFURLProtectionSpaceEqual(CFTypeRef cf1, CFTypeRef cf2) {
    const struct _CFURLProtectionSpace *a = (const struct _CFURLProtectionSpace *)cf1;
    const struct _CFURLProtectionSpace *b = (const struct _CFURLProtectionSpace *)cf2;
    return a->port == b->port
        && a->serverType == b->serverType
        && __CFURLProtectionSpaceSchemesEqual(a->scheme, b->scheme)
        && __CFURLProtectionSpaceStringsEqual(a->host, b->host)
        && __CFURLProtectionSpaceStringsEqual(a->realm, b->realm);
}

static CFHashCode __CFURLProtectionSpaceHash(CFTypeRef cf) {
    const struct _CFURLProtectionSpace *space = (const struct _CFURLProtectionSpace *)cf;
    CFHashCode hash = (CFHashCode)space->port;
    hash = hash * 31 + (CFHashCode)space->serverType;
    hash = hash * 31 + (space->host != NULL ? CFHash(space->host) : 0);
    hash = hash * 31 + (space->realm != NULL ? CFHash(space->realm) : 0);
    return hash;
}

static CFTypeID __kCFURLProtectionSpaceTypeID = _kCFRuntimeNotATypeID;

static const CFRuntimeClass __CFURLProtectionSpaceClass = {
    _kCFRuntimeScannedObject,
    "CFURLProtectionSpace",
    NULL,
    NULL,
    __CFURLProtectionSpaceDeallocate,
    __CFURLProtectionSpaceEqual,
    __CFURLProtectionSpaceHash,
    NULL,
    NULL
};

static void __CFURLProtectionSpaceInitialize(void) {
    __kCFURLProtectionSpaceTypeID = _CFRuntimeRegisterClass(&__CFURLProtectionSpaceClass);
}

CFTypeID CFURLProtectionSpaceGetTypeID(void) {
    if (__kCFURLProtectionSpaceTypeID == _kCFRuntimeNotATypeID) {
        __CFURLProtectionSpaceInitialize();
    }
    return __kCFURLProtectionSpaceTypeID;
}

static struct _CFURLProtectionSpace *_CFURLProtectionSpaceCreate(CFAllocatorRef allocator) {
    CFIndex size = sizeof(struct _CFURLProtectionSpace) - sizeof(CFRuntimeBase);
    return (struct _CFURLProtectionSpace *)_CFRuntimeCreateInstance(allocator, CFURLProtectionSpaceGetTypeID(), size, NULL);
}


CFURLProtectionSpaceRef CFURLProtectionSpaceCreate(CFAllocatorRef allocator, 
                                                   CFStringRef host,
                                                   CFIndex port, 
                                                   CFURLProtectionSpaceServerType serverType, 
                                                   CFStringRef realm, 
                                                   CFURLProtectionSpaceAuthenticationSchemeType scheme) {
    struct _CFURLProtectionSpace *space = _CFURLProtectionSpaceCreate(allocator);
    if (host != NULL) {
        space->host = CFStringCreateCopy(allocator, host);
    } else {
        space->host = NULL; // exception/crash?
    }
    space->port = port;
    space->serverType = serverType;
    if (realm != NULL) {
        space->realm = CFStringCreateCopy(allocator, realm);
    } else {
        space->realm = NULL;
    }

    space->scheme = scheme;

    return (CFURLProtectionSpaceRef)space;
}

CFURLProtectionSpaceAuthenticationSchemeType CFURLProtectionSpaceGetAuthenticationScheme(CFURLProtectionSpaceRef space) {
    return space->scheme;
}

CFArrayRef CFURLProtectionSpaceGetDistinguishedNames(CFURLProtectionSpaceRef space) {
    if (space == NULL) {
        return NULL;
    }
    return space->distinguishedNames;
}

CFStringRef CFURLProtectionSpaceGetHost(CFURLProtectionSpaceRef space) {
    return space->host;
}

CFIndex CFURLProtectionSpaceGetPort(CFURLProtectionSpaceRef space) {
    return space->port;
}

CFStringRef CFURLProtectionSpaceGetRealm(CFURLProtectionSpaceRef space) {
    return space->realm;
}

SecTrustRef CFURLProtectionSpaceGetServerTrust(CFURLProtectionSpaceRef space) {
    // Server-trust challenges are not yet dispatched; return NULL instead of trapping.
    (void)space;
    return NULL;
}

CFURLProtectionSpaceServerType CFURLProtectionSpaceGetServerType(CFURLProtectionSpaceRef space) {
    return space->serverType;
}

Boolean CFURLProtectionSpaceIsProxy(CFURLProtectionSpaceRef space) {
    return space->serverType >= kCFURLProtectionSpaceProxyHTTP;
}

Boolean CFURLProtectionSpaceReceivesCredentialSecurely(CFURLProtectionSpaceRef space) {
    if (space == NULL) {
        return false;
    }
    switch (space->serverType) {
        case kCFURLProtectionSpaceServerHTTPS:
        case kCFURLProtectionSpaceServerFTPS:
            return true;
        default:
            break;
    }
    // The other spaces, all proxies among them, are secure when the scheme does not send the password itself
    // (the answers of macOS 10.14.4 and 26.7.3 for every type and scheme).
    switch (space->scheme) {
        case kCFURLProtectionSpaceAuthenticationSchemeHTTPDigest:
        case kCFURLProtectionSpaceAuthenticationSchemeNTLM:
        case kCFURLProtectionSpaceAuthenticationSchemeNegotiate:
        case kCFURLProtectionSpaceAuthenticationSchemeClientCertificateRequested:
        case kCFURLProtectionSpaceAuthenticationSchemeServerTrustEvaluationRequested:
            return true;
        default:
            return false;
    }
}
