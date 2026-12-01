// Copyright (C) 2026 fr4nck
//
// kCFStreamPropertySSLContext, the stream property key for the SSLContextRef of a TLS stream. The documentation gives no
// string value: this test pins the symbol name Darling uses (GUESS, not probed on macOS) and checks that the key is a
// non-empty CFString that differs from the other SSL property keys. Darling defines the key only; a stream does not
// answer a copy under it (not checked).
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <stdio.h>

static int failures;

static void expect(int ok, const char *what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok)
        failures++;
}

int main(void)
{
    expect(kCFStreamPropertySSLContext != NULL && CFGetTypeID(kCFStreamPropertySSLContext) == CFStringGetTypeID(), "the key is a CFString");
    expect(CFStringGetLength(kCFStreamPropertySSLContext) > 0, "the key is not empty");
    expect(CFEqual(kCFStreamPropertySSLContext, CFSTR("kCFStreamPropertySSLContext")), "the key is its symbol name (GUESS)");
    expect(!CFEqual(kCFStreamPropertySSLContext, kCFStreamPropertySSLSettings), "differs from kCFStreamPropertySSLSettings");
    expect(!CFEqual(kCFStreamPropertySSLContext, kCFStreamPropertySSLPeerTrust), "differs from kCFStreamPropertySSLPeerTrust");
    return failures ? 1 : 0;
}
