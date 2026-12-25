// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: the error of a network stream, as a CFError (CFReadStreamCopyError) and as a CFStreamError
// (CFReadStreamGetError). Same results on macOS 26.7.3 (x86_64). Needs no network.
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <errno.h>
#include <netdb.h>
#include <stdio.h>

static int failures;

static void expect(int ok, const char *name)
{
    printf("%s: %s\n", ok ? "ok" : "FAIL", name);
    if (!ok)
        failures++;
}

static void show(CFReadStreamRef stream, CFStringRef domain, CFIndex code, CFIndex streamDomain, SInt32 streamCode, const char *name)
{
    CFErrorRef error;
    CFStreamError streamError;
    CFAbsoluteTime limit = CFAbsoluteTimeGetCurrent() + 15;
    CFDictionaryRef information;
    CFNumberRef resolver;
    int resolverCode = 0;

    CFReadStreamOpen(stream);
    CFReadStreamScheduleWithRunLoop(stream, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    while (CFReadStreamGetStatus(stream) != kCFStreamStatusError && CFAbsoluteTimeGetCurrent() < limit)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    error = CFReadStreamCopyError(stream);
    streamError = CFReadStreamGetError(stream);
    if (error == NULL) {
        expect(0, name);
        return;
    }
    information = CFErrorCopyUserInfo(error);
    expect(CFEqual(CFErrorGetDomain(error), domain) && CFErrorGetCode(error) == code
        && streamError.domain == streamDomain && streamError.error == streamCode, name);
    if (streamDomain == kCFStreamErrorDomainNetDB) {
        resolver = CFDictionaryGetValue(information, kCFGetAddrInfoFailureKey);
        expect(resolver != NULL && CFNumberGetValue(resolver, kCFNumberIntType, &resolverCode) && resolverCode == streamCode,
            "the user info has the getaddrinfo() error");
    }
    CFRelease(information);
    CFRelease(error);
    CFReadStreamClose(stream);
    CFRelease(stream);
}

static CFReadStreamRef socketStream(CFStringRef host, UInt32 port)
{
    CFReadStreamRef stream = NULL;
    CFStreamCreatePairWithSocketToHost(NULL, host, port, &stream, NULL);
    return stream;
}

int main(void)
{
    expect(CFEqual(kCFErrorDomainCFNetwork, CFSTR("kCFErrorDomainCFNetwork")), "the value of kCFErrorDomainCFNetwork");
    show(socketStream(CFSTR("127.0.0.1"), 1), kCFErrorDomainPOSIX, ECONNREFUSED, kCFStreamErrorDomainPOSIX, ECONNREFUSED, "socket stream: refused");
    show(socketStream(CFSTR("no-such-host.invalid"), 80), kCFErrorDomainCFNetwork, kCFHostErrorUnknown, kCFStreamErrorDomainNetDB, EAI_NONAME, "socket stream: unknown host");
    printf("%s, %d failures\n", failures == 0 ? "PASS" : "FAIL", failures);
    return failures != 0;
}
