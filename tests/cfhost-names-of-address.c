// Copyright (C) 2026 Lubos Dolezel
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFHost.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int failures;
static volatile sig_atomic_t blocking;

#define EXPECT(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); failures++; } } while (0)
#define NAME_MODE CFSTR("CFHostNamesTest")

struct callback_state {
    const char *check;
    int calls;
    Boolean releaseHost;
    Boolean cancelled;
    Boolean allowNumeric;
    int releases;
};

static void timedOut(int sig)
{
    static const char blockMessage[] = "FAIL: blocking name lookup exceeded the test deadline\n";
    static const char testMessage[] = "FAIL: asynchronous checks exceeded the test deadline\n";
    (void)sig;
    if (blocking)
        write(STDERR_FILENO, blockMessage, sizeof(blockMessage) - 1);
    else
        write(STDERR_FILENO, testMessage, sizeof(testMessage) - 1);
    _exit(1);
}

static void checkNames(CFHostRef host, Boolean allowNumeric, const char *check)
{
    Boolean resolved = false;
    CFArrayRef names = CFHostGetNames(host, &resolved);
    Boolean found = false;
    EXPECT(resolved && names && CFGetTypeID(names) == CFArrayGetTypeID(), check);
    if (!resolved || !names || CFGetTypeID(names) != CFArrayGetTypeID())
        return;

    for (CFIndex i = 0; i < CFArrayGetCount(names); i++) {
        CFTypeRef name = CFArrayGetValueAtIndex(names, i);
        EXPECT(CFGetTypeID(name) == CFStringGetTypeID(), check);
        if (CFGetTypeID(name) == CFStringGetTypeID()) {
            CFStringRef str = (CFStringRef)name;
            if (CFStringCompare(str, allowNumeric ? CFSTR("192.0.2.1") : CFSTR("localhost"),
                                kCFCompareCaseInsensitive) == kCFCompareEqualTo)
                found = true;
        }
    }
    EXPECT(found, check);
}

static void hostCallback(CFHostRef host, CFHostInfoType type, const CFStreamError *error, void *info)
{
    struct callback_state *state = info;
    CFStringRef mode = CFRunLoopCopyCurrentMode(CFRunLoopGetCurrent());
    EXPECT(CFRunLoopGetCurrent() == CFRunLoopGetMain(), "callback runs on the scheduled run loop");
    EXPECT(mode && CFEqual(mode, NAME_MODE), "callback runs in the scheduled mode");
    if (mode)
        CFRelease(mode);
    EXPECT(type == kCFHostNames, "callback type is kCFHostNames");
    state->calls++;
    if (!state->cancelled) {
        if (state->allowNumeric && error->error) {
            Boolean resolved = false;
            EXPECT(error->domain == kCFStreamErrorDomainNetDB && error->error == EAI_NONAME,
                   "no PTR name reports EAI_NONAME in the NetDB domain");
            EXPECT(CFHostGetNames(host, &resolved) == NULL && resolved, "completed name failure has no names");
        } else {
            EXPECT(error->error == 0, state->check);
            checkNames(host, state->allowNumeric, state->check);
        }
    }

    if (state->releaseHost && state->calls == 1)
        CFRelease(host);
}

static CFHostRef createHost(int family, const char *address, Boolean truncate)
{
    struct sockaddr_in v4 = {0};
    struct sockaddr_in6 v6 = {0};
    const void *bytes;
    size_t length;
    void *ip;

    if (family == AF_INET) {
        v4.sin_len = sizeof(v4);
        v4.sin_family = AF_INET;
        ip = &v4.sin_addr;
        bytes = &v4;
        length = sizeof(v4);
    } else {
        v6.sin6_len = sizeof(v6);
        v6.sin6_family = AF_INET6;
        ip = &v6.sin6_addr;
        bytes = &v6;
        length = sizeof(v6);
    }

    if (inet_pton(family, address, ip) != 1)
        return NULL;
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, bytes, truncate ? length - 5 : length);
    if (!data)
        return NULL;
    CFHostRef host = CFHostCreateWithAddress(kCFAllocatorDefault, data);
    CFRelease(data);
    return host;
}

static Boolean start(CFHostRef host, const char *check)
{
    CFStreamError error;
    Boolean started = CFHostStartInfoResolution(host, kCFHostNames, &error);
    EXPECT(started && error.error == 0, check);
    return started;
}

static void waitForCallback(void)
{
    CFRunLoopRunInMode(NAME_MODE, 0.6, false);
}

static void configure(CFHostRef host, struct callback_state *state)
{
    CFHostClientContext context = {0, state, NULL, NULL, NULL};
    EXPECT(CFHostSetClient(host, hostCallback, &context), "install callback");
    CFHostScheduleWithRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
}

static void releaseContext(const void *info)
{
    struct callback_state *state = (struct callback_state *)info;
    state->releases++;
}

static void testReleaseWhileUnscheduled(void)
{
    struct callback_state state = {.check = "release an unscheduled lookup"};
    CFHostClientContext context = {0, &state, NULL, releaseContext, NULL};
    CFHostRef host = createHost(AF_INET, "127.0.0.1", false);
    EXPECT(host, state.check);
    if (!host)
        return;

    EXPECT(CFHostSetClient(host, hostCallback, &context), "install callback with release hook");
    CFHostScheduleWithRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
    start(host, state.check);
    CFHostUnscheduleFromRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
    CFRelease(host);
    waitForCallback();
    EXPECT(state.releases == 1 && state.calls == 0, "dropping an unscheduled host disposes its pending lookup");
}

static void dispose(CFHostRef host)
{
    CFHostSetClient(host, NULL, NULL);
    CFHostUnscheduleFromRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
    CFRelease(host);
}

static void testLoopback(int family, const char *address, const char *check)
{
    CFHostRef host = createHost(family, address, false);
    struct callback_state state = {.check = check};
    EXPECT(host, check);
    if (!host)
        return;

    blocking = 1;
    if (start(host, check))
        checkNames(host, false, check);
    blocking = 0;

    configure(host, &state);
    if (start(host, check)) {
        EXPECT(state.calls == 0, "valid asynchronous start returns before callback");
        EXPECT(!CFHostStartInfoResolution(host, kCFHostNames, NULL), "duplicate start is rejected");
        waitForCallback();
        EXPECT(state.calls == 1, check);
        if (state.calls == 1 && start(host, "start a second lookup after completion")) {
            waitForCallback();
            EXPECT(state.calls == 2, "second lookup delivers exactly one new callback");
        }
    }
    dispose(host);
}

static void testLifecycle(const char *check, Boolean cancel, Boolean clear, Boolean unschedule, Boolean release)
{
    struct callback_state state = {.check = check, .releaseHost = release, .cancelled = cancel};
    CFHostRef host = createHost(AF_INET, "127.0.0.1", false);
    EXPECT(host, check);
    if (!host)
        return;

    configure(host, &state);
    if (start(host, check)) {
        if (cancel) {
            CFHostCancelInfoResolution(host, kCFHostNames);
            CFHostCancelInfoResolution(host, kCFHostNames);
        }
        if (clear)
            CFHostSetClient(host, NULL, NULL);
        if (unschedule)
            CFHostUnscheduleFromRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);

        waitForCallback();
        EXPECT(state.calls == ((clear || unschedule) ? 0 : 1), check);

        if (unschedule) {
            CFHostScheduleWithRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
            waitForCallback();
            EXPECT(state.calls == 1, "rescheduling delivers the pending reply once");
        }
    }
    if (!release || state.calls == 0)
        dispose(host);
}

// Cut into the address itself: a missing scope id alone is accepted.
static void testBadLength(void)
{
    CFHostRef host = createHost(AF_INET6, "::1", true);
    CFStreamError error;
    EXPECT(host, "create host with a truncated address");
    if (!host)
        return;

    EXPECT(!CFHostStartInfoResolution(host, kCFHostNames, &error), "reject a truncated sockaddr");
    EXPECT(error.domain == kCFStreamErrorDomainNetDB && error.error != 0, "truncated sockaddr reports NetDB error");
    CFRelease(host);
}

static void testNoName(void)
{
    struct callback_state state = {.check = "TEST-NET address result", .allowNumeric = true};
    CFHostRef host = createHost(AF_INET, "192.0.2.1", false);
    EXPECT(host, state.check);
    if (!host)
        return;

    configure(host, &state);
    if (start(host, state.check)) {
        CFRunLoopRunInMode(NAME_MODE, 0.8, false);
        if (!state.calls) {
            state.cancelled = true;
            CFHostCancelInfoResolution(host, kCFHostNames);
            waitForCallback();
        }
        EXPECT(state.calls == 1, "TEST-NET address completes or cancels exactly once");
    }
    dispose(host);
}

int main(void)
{
    signal(SIGALRM, timedOut);
    alarm(9);

    testLoopback(AF_INET, "127.0.0.1", "IPv4 loopback resolves to localhost");
    testLoopback(AF_INET6, "::1", "IPv6 loopback resolves to localhost");
    testLoopback(AF_INET6, "::ffff:127.0.0.1", "IPv4-mapped loopback resolves to localhost");
    testLifecycle("cancel delivers a single completion", true, false, false, false);
    testLifecycle("release from callback", false, false, false, true);
    testLifecycle("clearing the client suppresses the callback", false, true, false, false);
    testLifecycle("unscheduling suppresses delivery in that mode", false, false, true, false);
    testReleaseWhileUnscheduled();
    testBadLength();
    testNoName();

    alarm(0);
    if (failures)
        return 1;
    printf("PASS\n");
    return 0;
}
