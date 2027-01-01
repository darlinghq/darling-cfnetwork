// Copyright (C) 2026 Lubos Dolezel
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFHost.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

#define NAME_MODE CFSTR("CFHostNamesOfNameTest")
#define EXPECT(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); failures++; } } while (0)

static int failures;

struct callback_state {
    CFStringRef name;
    int calls;
};

static void timedOut(int sig)
{
    (void)sig;
    static const char message[] = "FAIL: names-of-name test timed out\n";
    write(STDERR_FILENO, message, sizeof(message) - 1);
    _exit(1);
}

static void checkNames(CFHostRef host, CFStringRef name)
{
    Boolean resolved = false;
    CFArrayRef names = CFHostGetNames(host, &resolved);
    EXPECT(resolved && names && CFArrayGetCount(names) > 0, "the host has resolved names");
    if (names)
        EXPECT(CFArrayContainsValue(names, CFRangeMake(0, CFArrayGetCount(names)), name),
               "the supplied name remains available");
    EXPECT(CFHostGetAddressing(host, NULL) == NULL, "the names lookup needs no address");
}

static void hostCallback(CFHostRef host, CFHostInfoType type, const CFStreamError *error, void *info)
{
    struct callback_state *state = info;
    CFStringRef mode = CFRunLoopCopyCurrentMode(CFRunLoopGetCurrent());

    EXPECT(CFRunLoopGetCurrent() == CFRunLoopGetMain() && mode && CFEqual(mode, NAME_MODE),
           "callback runs on the scheduled loop and mode");
    if (mode)
        CFRelease(mode);
    EXPECT(type == kCFHostNames && error->error == 0, "known name completes successfully");
    state->calls++;
    checkNames(host, state->name);
}

static void testName(CFStringRef name)
{
    CFHostRef host = CFHostCreateWithName(NULL, name);
    struct callback_state state = {name, 0};
    CFHostClientContext context = {0, &state, NULL, NULL, NULL};
    CFStreamError error;

    EXPECT(host, "create a host from a name alone");
    if (!host)
        return;

    EXPECT(CFHostStartInfoResolution(host, kCFHostNames, &error), "start a blocking names lookup");
    EXPECT(error.error == 0, "blocking names lookup succeeds");
    checkNames(host, name);

    EXPECT(CFHostSetClient(host, hostCallback, &context), "install names callback");
    EXPECT(CFHostStartInfoResolution(host, kCFHostNames, &error), "start names lookup before scheduling");
    EXPECT(error.error == 0 && state.calls == 0, "asynchronous start succeeds and defers delivery");
    CFHostScheduleWithRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
    CFRunLoopRunInMode(NAME_MODE, 0.6, false);
    EXPECT(state.calls == 1, "the names lookup delivers once after scheduling");
    CFHostUnscheduleFromRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
    CFHostSetClient(host, NULL, NULL);
    CFRelease(host);
}

int main(void)
{
    signal(SIGALRM, timedOut);
    alarm(5);

    puts("Checking blocking and asynchronous names lookups on name-only hosts");
    testName(CFSTR("localhost"));
    testName(CFSTR("cfhost.invalid"));

    alarm(0);
    if (failures)
        return 1;
    puts("PASS");
    return 0;
}
