//
//  CFError.c
//  CFNetwork
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//  Copyright (C) 2026 Lubos Dolezel
//

// The error of a stream as a CFError and as a CFStreamError. CoreFoundation's streams call these two functions.

#include <CoreFoundation/CFError.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFString.h>
#include <CFNetwork/CFNetworkErrors.h>
#include "CFHost.h"
#include "CFHTTPStream.h"
#include "CFFTPStream.h"
#include "CFHTTPAuthentication.h"
#include "CFNetServices.h"
#include "CFSocketStream.h"
#include "CFNetworkInternal.h"

// The original CFStreamError, in the user info of the CFError made from it (macOS uses the same keys).
#define STREAM_ERROR_DOMAIN_KEY CFSTR("_kCFStreamErrorDomainKey")
#define STREAM_ERROR_CODE_KEY CFSTR("_kCFStreamErrorCodeKey")

static void setNumber(CFMutableDictionaryRef dictionary, CFStringRef key, CFIndex number) {
    CFNumberRef value = CFNumberCreate(kCFAllocatorDefault, kCFNumberCFIndexType, &number);
    CFDictionarySetValue(dictionary, key, value);
    CFRelease(value);
}

static Boolean getNumber(CFDictionaryRef dictionary, CFStringRef key, CFIndex *number) {
    CFTypeRef value = CFDictionaryGetValue(dictionary, key);
    return value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()
        && CFNumberGetValue((CFNumberRef)value, kCFNumberCFIndexType, number);
}

static CFIndex codeForHTTPStreamError(SInt32 error) {
    switch (error) {
        case kCFStreamErrorHTTPParseFailure:
            return kCFErrorHTTPParseFailure;
        case kCFStreamErrorHTTPRedirectionLoop:
            return kCFErrorHTTPRedirectionLoopDetected;
        case kCFStreamErrorHTTPBadURL:
            return kCFErrorHTTPBadURL;
        case kCFStreamErrorHTTPAuthenticationTypeUnsupported:
            return kCFErrorHTTPAuthenticationTypeUnsupported;
        case kCFStreamErrorHTTPAuthenticationBadUserName:
        case kCFStreamErrorHTTPAuthenticationBadPassword:
            return kCFErrorHTTPBadCredentials;
        default:
            return error;
    }
}

extern CFErrorRef _CFErrorCreateWithStreamError(CFAllocatorRef allocator, CFStreamError *err);
CFErrorRef _CFErrorCreateWithStreamError(CFAllocatorRef allocator, CFStreamError *err) {
    CFStringRef domain = kCFErrorDomainCFNetwork;
    CFIndex code = err->error;
    CFMutableDictionaryRef information = CFDictionaryCreateMutable(allocator, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);

    setNumber(information, STREAM_ERROR_DOMAIN_KEY, err->domain);
    setNumber(information, STREAM_ERROR_CODE_KEY, err->error);

    if (err->domain == kCFStreamErrorDomainPOSIX) {
        domain = kCFErrorDomainPOSIX;
    } else if (err->domain == kCFStreamErrorDomainMacOSStatus || err->domain == kCFStreamErrorDomainSSL) {
        domain = kCFErrorDomainOSStatus;
    } else if (err->domain == kCFStreamErrorDomainMach) {
        domain = kCFErrorDomainMach;
    } else if (err->domain == kCFStreamErrorDomainNetDB) {
        // documented: the getaddrinfo() error is under kCFGetAddrInfoFailureKey
        code = kCFHostErrorUnknown;
        setNumber(information, kCFGetAddrInfoFailureKey, err->error);
    } else if (err->domain == kCFStreamErrorDomainHTTP) {
        code = codeForHTTPStreamError(err->error);
    }

    CFErrorRef result = CFErrorCreate(allocator, domain, code, information);
    CFRelease(information);
    return result;
}

extern CFStreamError _CFStreamErrorFromCFError(CFErrorRef err);
CFStreamError _CFStreamErrorFromCFError(CFErrorRef err) {
    CFStreamError error = { kCFStreamErrorDomainCustom, (SInt32)CFErrorGetCode(err) };
    CFStringRef domain = CFErrorGetDomain(err);
    CFDictionaryRef information = CFErrorCopyUserInfo(err);
    CFIndex streamDomain, streamCode;
    Boolean original = information != NULL && getNumber(information, STREAM_ERROR_DOMAIN_KEY, &streamDomain)
        && getNumber(information, STREAM_ERROR_CODE_KEY, &streamCode);

    if (original) {
        error.domain = streamDomain;
        error.error = (SInt32)streamCode;
    } else if (CFEqual(domain, kCFErrorDomainPOSIX)) {
        error.domain = kCFStreamErrorDomainPOSIX;
    } else if (CFEqual(domain, kCFErrorDomainOSStatus)) {
        error.domain = kCFStreamErrorDomainMacOSStatus;
    } else if (CFEqual(domain, kCFErrorDomainMach)) {
        error.domain = kCFStreamErrorDomainMach;
    }
    if (information != NULL) {
        CFRelease(information);
    }
    return error;
}
