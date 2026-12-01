// Copyright (C) 2026 fr4nck
//
// kCFStreamPropertySSLContext, the stream property key for the SSLContextRef of a TLS stream. The documentation gives no
// string value: this test pins the symbol name macOS 26.7.3 and 10.14.4 report (black-box observation) and checks that the key is a
// non-empty CFString that differs from the other SSL property keys. A socket stream with a security level answers a copy
// under the key with the SSLContextRef (the pointer that kCFStreamPropertySocketSSLContext wraps in a CFData, retained for the
// caller), and with NULL before it has a context. The stream connects to a listening socket of this process; no TLS
// handshake takes place.
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* not in the public headers of CFNetwork, but exported by it */
extern const CFStringRef kCFStreamPropertySSLContext;
extern const CFStringRef kCFStreamPropertySocketSSLContext;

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
    expect(CFEqual(kCFStreamPropertySSLContext, CFSTR("kCFStreamPropertySSLContext")), "the key is its symbol name");
    expect(!CFEqual(kCFStreamPropertySSLContext, kCFStreamPropertySSLSettings), "differs from kCFStreamPropertySSLSettings");
    expect(!CFEqual(kCFStreamPropertySSLContext, kCFStreamPropertySSLPeerTrust), "differs from kCFStreamPropertySSLPeerTrust");
    expect(!CFEqual(kCFStreamPropertySSLContext, kCFStreamPropertySocketSSLContext), "differs from kCFStreamPropertySocketSSLContext");

    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in addr;
    socklen_t length = sizeof(addr);

    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (listener < 0 || bind(listener, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(listener, 4) != 0 ||
        getsockname(listener, (struct sockaddr *)&addr, &length) != 0) {
        printf("FAIL cannot listen\n");
        return 1;
    }

    CFReadStreamRef read = NULL;
    CFWriteStreamRef write = NULL;

    CFStreamCreatePairWithSocketToHost(NULL, CFSTR("127.0.0.1"), ntohs(addr.sin_port), &read, &write);
    expect(read != NULL && write != NULL, "socket stream pair");
    if (!read || !write)
        return 1;

    CFTypeRef context = CFReadStreamCopyProperty(read, kCFStreamPropertySSLContext);
    expect(context == NULL, "no context before a security level is set");

    expect(CFReadStreamSetProperty(read, kCFStreamPropertySocketSecurityLevel, kCFStreamSocketSecurityLevelNegotiatedSSL), "read stream security level");
    expect(CFWriteStreamSetProperty(write, kCFStreamPropertySocketSecurityLevel, kCFStreamSocketSecurityLevelNegotiatedSSL), "write stream security level");
    CFReadStreamOpen(read);
    CFWriteStreamOpen(write);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);

    context = CFReadStreamCopyProperty(read, kCFStreamPropertySSLContext);
    CFDataRef wrapper = (CFDataRef)CFReadStreamCopyProperty(read, kCFStreamPropertySocketSSLContext);

    expect(context != NULL, "the read stream answers a context");
    expect(wrapper != NULL && CFGetTypeID(wrapper) == CFDataGetTypeID() && CFDataGetLength(wrapper) == (CFIndex)sizeof(void *),
           "the socket-context key answers a CFData holding a pointer");
    if (context && wrapper && CFDataGetLength(wrapper) == (CFIndex)sizeof(void *)) {
        void *pointer;

        memcpy(&pointer, CFDataGetBytePtr(wrapper), sizeof(pointer));
        expect(pointer == (void *)context, "the context is the pointer inside the wrapper");
        expect(CFGetRetainCount(context) >= 2, "the copy is retained for the caller");
    }
    CFTypeRef writeContext = CFWriteStreamCopyProperty(write, kCFStreamPropertySSLContext);

    expect(writeContext == context, "the write stream answers the same context");

    if (writeContext)
        CFRelease(writeContext);
    if (context)
        CFRelease(context);
    if (wrapper)
        CFRelease(wrapper);
    CFReadStreamClose(read);
    CFWriteStreamClose(write);
    CFRelease(read);
    CFRelease(write);
    close(listener);
    return failures ? 1 : 0;
}
