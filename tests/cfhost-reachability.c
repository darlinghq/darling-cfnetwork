// Copyright (C) 2026 Lubos Dolezel
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFHost.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define REACH_MODE CFSTR("CFHostReachabilityTest")
#define EXPECT(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); failures++; } } while (0)

static int failures;

struct callback_state {
    const char *check;
    int calls;
    int releases;
    Boolean cancelled;
    Boolean cancelInside;
    Boolean unscheduleInside;
    Boolean releaseInside;
    Boolean restartInside;
    CFStreamError error;
    SCNetworkReachabilityFlags flags;
};

static void timedOut(int sig)
{
    (void)sig;
    static const char message[] = "FAIL: reachability test timed out\n";
    write(STDERR_FILENO, message, sizeof(message) - 1);
    _exit(1);
}

static Boolean readFlags(CFHostRef host, SCNetworkReachabilityFlags *flags, const char *check)
{
    Boolean resolved = false;
    CFDataRef data = CFHostGetReachability(host, &resolved);
    Boolean valid = resolved && data && CFDataGetLength(data) == sizeof(*flags);
    EXPECT(valid, check);
    if (valid)
        memcpy(flags, CFDataGetBytePtr(data), sizeof(*flags));
    return valid;
}

static Boolean start(CFHostRef host, const char *check)
{
    CFStreamError error;
    Boolean started = CFHostStartInfoResolution(host, kCFHostReachability, &error);
    EXPECT(started && error.error == 0, check);
    return started;
}

static void hostCallback(CFHostRef host, CFHostInfoType type, const CFStreamError *error, void *info)
{
    struct callback_state *state = info;
    CFStringRef mode = CFRunLoopCopyCurrentMode(CFRunLoopGetCurrent());
    EXPECT(CFRunLoopGetCurrent() == CFRunLoopGetMain(), "callback runs on the scheduled loop");
    EXPECT(mode && CFEqual(mode, REACH_MODE), "callback runs in the scheduled mode");
    if (mode)
        CFRelease(mode);
    EXPECT(type == kCFHostReachability, "callback type is reachability");

    state->calls++;
    state->error = *error;
    if (state->cancelled) {
        Boolean resolved = false;
        EXPECT(error->error == 0, "cancel reports no error");
        EXPECT(CFHostGetReachability(host, &resolved) == NULL && resolved, "cancel publishes no flags");
    } else {
        EXPECT(error->error == 0, state->check);
        if (!error->error)
            readFlags(host, &state->flags, state->check);
    }

    if (state->calls == 1) {
        if (state->cancelInside)
            CFHostCancelInfoResolution(host, kCFHostReachability);
        if (state->unscheduleInside)
            CFHostUnscheduleFromRunLoop(host, CFRunLoopGetCurrent(), REACH_MODE);
        if (state->restartInside)
            start(host, "restart reachability inside the callback");
        if (state->releaseInside)
            CFRelease(host);
    }
}

static void releaseContext(const void *info)
{
    struct callback_state *state = (struct callback_state *)info;
    state->releases++;
}

static void configure(CFHostRef host, struct callback_state *state, Boolean schedule)
{
    CFHostClientContext context = {0, state, NULL, releaseContext, NULL};
    EXPECT(CFHostSetClient(host, hostCallback, &context), "install reachability callback");
    if (schedule)
        CFHostScheduleWithRunLoop(host, CFRunLoopGetCurrent(), REACH_MODE);
}

static void dispose(CFHostRef host)
{
    CFHostSetClient(host, NULL, NULL);
    CFHostUnscheduleFromRunLoop(host, CFRunLoopGetCurrent(), REACH_MODE);
    CFRelease(host);
}

static void waitForCallbacks(void)
{
    CFRunLoopRunInMode(REACH_MODE, 0.6, false);
}

static size_t makeAddress(struct sockaddr_storage *storage, int family, const char *text)
{
    memset(storage, 0, sizeof(*storage));
    if (family == AF_INET) {
        struct sockaddr_in *address = (struct sockaddr_in *)storage;
        address->sin_len = sizeof(*address);
        address->sin_family = AF_INET;
        if (inet_pton(AF_INET, text, &address->sin_addr) == 1)
            return sizeof(*address);
    } else {
        struct sockaddr_in6 *address = (struct sockaddr_in6 *)storage;
        address->sin6_len = sizeof(*address);
        address->sin6_family = AF_INET6;
        if (inet_pton(AF_INET6, text, &address->sin6_addr) == 1)
            return sizeof(*address);
    }
    return 0;
}

static CFHostRef hostFromBytes(const void *bytes, size_t length)
{
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, bytes, length);
    if (!data)
        return NULL;
    CFHostRef host = CFHostCreateWithAddress(kCFAllocatorDefault, data);
    CFRelease(data);
    return host;
}

static CFHostRef hostFromName(const char *text)
{
    CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, text, kCFStringEncodingUTF8);
    if (!name)
        return NULL;
    CFHostRef host = CFHostCreateWithName(kCFAllocatorDefault, name);
    CFRelease(name);
    return host;
}

static void scCallback(SCNetworkReachabilityRef target, SCNetworkReachabilityFlags flags, void *info)
{
    struct callback_state *state = info;
    (void)target;
    state->calls++;
    state->flags = flags;
}

static void testFlags(int family, const char *input, Boolean numeric, const char *check)
{
    struct sockaddr_storage storage;
    Boolean byName = family == AF_UNSPEC;
    size_t length = byName ? 0 : makeAddress(&storage, family, input);
    CFHostRef host = byName ? hostFromName(input) : hostFromBytes(&storage, length);
    SCNetworkReachabilityRef target = byName ? SCNetworkReachabilityCreateWithName(NULL, input) :
        SCNetworkReachabilityCreateWithAddress(NULL, (const struct sockaddr *)&storage);
    struct callback_state state = {.check = check};
    struct callback_state sc = {0};
    SCNetworkReachabilityFlags blockingFlags;
    Boolean readBlocking = false;
    Boolean scScheduled = false;

    printf("Checking %s in blocking and asynchronous modes\n", check);
    EXPECT(host && target, check);
    if (!host || !target)
        goto done;

    if (start(host, check))
        readBlocking = readFlags(host, &blockingFlags, check);
    configure(host, &state, true);
    if (!byName || numeric) {
        sc.calls = SCNetworkReachabilityGetFlags(target, &sc.flags);
    } else {
        SCNetworkReachabilityContext context = {0, &sc, NULL, NULL, NULL};
        EXPECT(SCNetworkReachabilitySetCallback(target, scCallback, &context), "install SC callback");
        scScheduled = SCNetworkReachabilityScheduleWithRunLoop(target, CFRunLoopGetCurrent(), REACH_MODE);
        EXPECT(scScheduled, "schedule SC name lookup");
    }

    if (start(host, check)) {
        EXPECT(state.calls == 0, "start returns before asynchronous delivery");
        waitForCallbacks();
        EXPECT(state.calls == 1 && state.error.error == 0, check);
        EXPECT(sc.calls >= 1, "SystemConfiguration produces flags");
        if (state.calls == 1 && sc.calls && readBlocking)
            EXPECT(state.flags == sc.flags && blockingFlags == sc.flags, "flags agree with SystemConfiguration");
    }

done:
    if (scScheduled)
        SCNetworkReachabilityUnscheduleFromRunLoop(target, CFRunLoopGetCurrent(), REACH_MODE);
    if (target)
        CFRelease(target);
    if (host)
        dispose(host);
}

static void testInvalid(CFHostRef host, const char *check)
{
    struct callback_state state = {.check = check};
    CFStreamError error;

    printf("Checking %s\n", check);
    EXPECT(host, check);
    if (!host)
        return;
    EXPECT(!CFHostStartInfoResolution(host, kCFHostReachability, &error), check);
    EXPECT(error.domain == kCFStreamErrorDomainNetDB && error.error == HOST_NOT_FOUND, check);
    configure(host, &state, true);
    EXPECT(!CFHostStartInfoResolution(host, kCFHostReachability, &error), check);
    EXPECT(error.domain == kCFStreamErrorDomainNetDB && error.error == HOST_NOT_FOUND, check);
    waitForCallbacks();
    EXPECT(state.calls == 0 && CFHostGetReachability(host, NULL) == NULL, check);
    dispose(host);
}

static void testAccepted(CFHostRef host, const char *check)
{
    SCNetworkReachabilityFlags flags;

    printf("Checking %s\n", check);
    EXPECT(host, check);
    if (!host)
        return;
    if (start(host, check))
        readFlags(host, &flags, check);
    CFRelease(host);
}

static void testLifecycle(const char *name, const char *check, Boolean cancel, Boolean unschedule, Boolean drop,
                          Boolean inside, Boolean restart)
{
    // A numeric name is answered at once, so cancelling it changes nothing.
    struct callback_state state = {.check = check, .cancelled = cancel && !inside && !strcmp(name, "localhost"),
        .cancelInside = cancel && inside,
        .unscheduleInside = unschedule && inside, .releaseInside = drop && inside, .restartInside = restart};
    CFHostRef host = hostFromName(name);
    Boolean released = false;
    int expected = restart ? 2 : 1;

    printf("Checking %s\n", check);
    EXPECT(host, check);
    if (!host)
        return;
    configure(host, &state, true);
    if (start(host, check)) {
        if (cancel && !inside) {
            CFHostCancelInfoResolution(host, kCFHostReachability);
            CFHostCancelInfoResolution(host, kCFHostReachability);
        }
        if (unschedule && !inside)
            CFHostUnscheduleFromRunLoop(host, CFRunLoopGetCurrent(), REACH_MODE);
        if (drop && !inside) {
            CFRelease(host);
            released = true;
        }

        waitForCallbacks();
        if (unschedule && !inside) {
            EXPECT(state.calls == 0, "an unscheduled lookup cannot deliver");
            if (!released) {
                CFHostScheduleWithRunLoop(host, CFRunLoopGetCurrent(), REACH_MODE);
                waitForCallbacks();
            } else {
                expected = 0;
            }
        }
        EXPECT(state.calls == expected, check);
        if (state.releaseInside && state.calls)
            released = true;
    }
    if (!released)
        dispose(host);
    EXPECT(state.releases == 1, "release the client context exactly once");
}

static void testNeverScheduled(const char *name)
{
    struct callback_state state = {.check = "release a never-scheduled lookup"};
    CFHostRef host = hostFromName(name);

    EXPECT(host, state.check);
    if (!host)
        return;
    configure(host, &state, false);
    start(host, state.check);
    CFRelease(host);
    EXPECT(state.releases == 1 && state.calls == 0, state.check);
}

struct wake_state {
    CFHostRef host;
    CFRunLoopRef loop;
    Boolean started;
    CFStreamError error;
};

static void *startOnSleepingLoop(void *info)
{
    struct wake_state *wake = info;
    for (int i = 0; i < 500 && !CFRunLoopIsWaiting(wake->loop); i++)
        usleep(1000);
    wake->started = CFRunLoopIsWaiting(wake->loop) &&
        CFHostStartInfoResolution(wake->host, kCFHostReachability, &wake->error);
    return NULL;
}

static void keepWaiting(CFRunLoopTimerRef timer, void *info)
{
    (void)timer;
    (void)info;
}

static void testWakeup(void)
{
    struct callback_state state = {.check = "deliver promptly on a sleeping run loop"};
    struct wake_state wake = {.host = hostFromName("127.0.0.1"), .loop = CFRunLoopGetCurrent()};
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 10, 0, 0, 0,
        keepWaiting, NULL);
    pthread_t thread;

    puts("Checking wakeup of a run loop sleeping on another thread");
    EXPECT(wake.host && timer, state.check);
    if (wake.host && timer) {
        configure(wake.host, &state, true);
        CFRunLoopAddTimer(wake.loop, timer, REACH_MODE);
        int rc = pthread_create(&thread, NULL, startOnSleepingLoop, &wake);
        EXPECT(rc == 0, "create the starter thread");
        if (rc == 0) {
            CFAbsoluteTime before = CFAbsoluteTimeGetCurrent();
            SInt32 result = CFRunLoopRunInMode(REACH_MODE, 2, true);
            CFTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - before;
            pthread_join(thread, NULL);
            EXPECT(wake.started && wake.error.error == 0, "start while the delivery loop sleeps");
            EXPECT(result == kCFRunLoopRunHandledSource && state.calls == 1 && elapsed < 1.5, state.check);
        }
    }
    if (timer) {
        CFRunLoopTimerInvalidate(timer);
        CFRelease(timer);
    }
    if (wake.host)
        dispose(wake.host);
}

#define RESTART_ROUNDS 200

struct restart_test;

struct restart_reply {
    struct restart_test *test;
    Boolean replacement;
    int calls;
};

struct restart_test {
    pthread_mutex_t lock;
    pthread_cond_t received;
    CFHostRef host;
    Boolean done;
    Boolean startsSucceeded;
    struct restart_reply first[RESTART_ROUNDS];
    struct restart_reply second[RESTART_ROUNDS];
};

static void restartCallback(CFHostRef host, CFHostInfoType type, const CFStreamError *error, void *info)
{
    struct restart_reply *reply = info;
    struct restart_test *test = reply->test;
    CFStringRef mode = CFRunLoopCopyCurrentMode(CFRunLoopGetCurrent());
    SCNetworkReachabilityFlags flags;

    EXPECT(CFRunLoopGetCurrent() == CFRunLoopGetMain() && mode && CFEqual(mode, REACH_MODE),
           "racing callback runs on the scheduled loop and mode");
    if (mode)
        CFRelease(mode);
    EXPECT(type == kCFHostReachability, "racing callback has the requested type");
    if (reply->replacement) {
        EXPECT(error->error == 0, "replacement does not receive the old cancellation");
        if (!error->error)
            readFlags(host, &flags, "replacement has valid flags");
    }

    pthread_mutex_lock(&test->lock);
    reply->calls++;
    if (reply->replacement)
        pthread_cond_signal(&test->received);
    pthread_mutex_unlock(&test->lock);
}

static Boolean startRound(CFHostRef host, struct restart_reply *reply)
{
    CFStreamError error;
    CFHostClientContext context = {0, reply, NULL, NULL, NULL};
    return CFHostSetClient(host, restartCallback, &context) &&
        CFHostStartInfoResolution(host, kCFHostReachability, &error) && error.error == 0;
}

static void *restartOnWorker(void *info)
{
    struct restart_test *test = info;
    int i;

    for (i = 0; i < RESTART_ROUNDS; i++) {
        if (!startRound(test->host, &test->first[i]))
            break;
        CFHostCancelInfoResolution(test->host, kCFHostReachability);
        CFHostSetClient(test->host, NULL, NULL);
        if (!startRound(test->host, &test->second[i]))
            break;

        pthread_mutex_lock(&test->lock);
        while (!test->second[i].calls)
            pthread_cond_wait(&test->received, &test->lock);
        pthread_mutex_unlock(&test->lock);
        CFHostSetClient(test->host, NULL, NULL);
    }

    pthread_mutex_lock(&test->lock);
    test->startsSucceeded = i == RESTART_ROUNDS;
    test->done = true;
    pthread_mutex_unlock(&test->lock);
    CFRelease(test->host);
    return NULL;
}

static void testRestarts(void)
{
    struct restart_test test = {.lock = PTHREAD_MUTEX_INITIALIZER, .received = PTHREAD_COND_INITIALIZER,
        .host = hostFromName("localhost")};
    pthread_t thread;

    puts("Checking 200 cancel and restart rounds while another thread delivers callbacks");
    EXPECT(test.host, "create a host for the cancel and restart test");
    if (!test.host)
        goto done;
    for (int i = 0; i < RESTART_ROUNDS; i++) {
        test.first[i].test = &test;
        test.second[i].test = &test;
        test.second[i].replacement = true;
    }
    CFHostScheduleWithRunLoop(test.host, CFRunLoopGetCurrent(), REACH_MODE);
    CFRetain(test.host);
    int rc = pthread_create(&thread, NULL, restartOnWorker, &test);
    EXPECT(rc == 0, "create the cancel and restart thread");
    if (rc == 0) {
        for (;;) {
            CFRunLoopRunInMode(REACH_MODE, 0.02, true);
            pthread_mutex_lock(&test.lock);
            Boolean done = test.done;
            pthread_mutex_unlock(&test.lock);
            if (done)
                break;
            usleep(1000);
        }
        pthread_join(thread, NULL);
        EXPECT(test.startsSucceeded, "all 200 replacement lookups started");
        for (int i = 0; i < RESTART_ROUNDS; i++) {
            EXPECT(test.first[i].calls <= 1, "an older lookup delivers at most once");
            EXPECT(test.second[i].calls == 1, "each replacement delivers exactly once");
        }
    } else {
        CFRelease(test.host);
    }
    dispose(test.host);

done:
    pthread_cond_destroy(&test.received);
    pthread_mutex_destroy(&test.lock);
}

int main(void)
{
    struct sockaddr_storage storage;
    size_t length;

    signal(SIGALRM, timedOut);
    alarm(45);

    testFlags(AF_INET, "127.0.0.1", false, "IPv4 loopback");
    testFlags(AF_INET6, "::1", false, "IPv6 loopback");
    testFlags(AF_UNSPEC, "127.0.0.1", true, "numeric IPv4 name");
    testFlags(AF_UNSPEC, "::1", true, "numeric IPv6 name");
    testFlags(AF_UNSPEC, "localhost", false, "localhost");
    testFlags(AF_INET, "192.0.2.1", false, "RFC 5737 TEST-NET-1 address");

    length = makeAddress(&storage, AF_INET6, "::1");
    testAccepted(hostFromBytes(&storage, length - 1), "truncated IPv6 sockaddr");
    ((struct sockaddr *)&storage)->sa_len = length + 1;
    testAccepted(hostFromBytes(&storage, length), "sa_len larger than the CFData");
    ((struct sockaddr *)&storage)->sa_len = length - 1;
    testInvalid(hostFromBytes(&storage, length), "sa_len shorter than the family size");
    ((struct sockaddr *)&storage)->sa_len = length;
    ((struct sockaddr *)&storage)->sa_family = 0xff;
    testInvalid(hostFromBytes(&storage, length), "unknown sockaddr family");
    testInvalid(hostFromBytes(&storage, 0), "host with no usable sockaddr");
    testInvalid(hostFromName(""), "host with neither an address nor a usable name");

    testLifecycle("127.0.0.1", "cancel before delivery", true, false, false, false, false);
    testLifecycle("localhost", "cancel a named lookup before delivery", true, false, false, false, false);
    testLifecycle("127.0.0.1", "cancel and release before delivery", true, false, true, false, false);
    testLifecycle("127.0.0.1", "release before delivery", false, false, true, false, false);
    testLifecycle("127.0.0.1", "unschedule and reschedule before delivery", false, true, false, false, false);
    testLifecycle("127.0.0.1", "unschedule and release numeric lookup before delivery", false, true, true, false, false);
    testLifecycle("localhost", "unschedule and release named lookup before delivery", false, true, true, false, false);
    testLifecycle("localhost", "unschedule and reschedule named lookup", false, true, false, false, false);
    testLifecycle("127.0.0.1", "cancel, unschedule and release inside the callback", true, true, true, true, false);
    testLifecycle("127.0.0.1", "restart inside the callback", false, false, false, true, true);
    testLifecycle("localhost", "restart a named lookup inside the callback", false, false, false, true, true);
    puts("Checking release of never-scheduled numeric and named lookups");
    testNeverScheduled("127.0.0.1");
    testNeverScheduled("localhost");
    testWakeup();
    testRestarts();

    alarm(0);
    if (failures)
        return 1;
    puts("PASS");
    return 0;
}
