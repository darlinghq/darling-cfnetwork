// Copyright (C) 2026 Lubos Dolezel
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFHost.h>
#include <netdb.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

#define NAME_MODE CFSTR("CFHostNamesOfNameTest")
#define EXPECT(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); failures++; } } while (0)

static int failures;

static void timedOut(int sig)
{
    (void)sig;
    static const char message[] = "FAIL: names-of-name test timed out\n";
    write(STDERR_FILENO, message, sizeof(message) - 1);
    _exit(1);
}

static void hostCallback(CFHostRef host, CFHostInfoType type, const CFStreamError *error, void *info)
{
    (void)host;
    (void)type;
    (void)error;
    ++*(int *)info;
}

static void checkRefused(CFHostRef host, const char *check)
{
    CFStreamError error = {0, 0};
    EXPECT(!CFHostStartInfoResolution(host, kCFHostNames, &error), check);
    EXPECT(error.domain == kCFStreamErrorDomainNetDB && error.error == NETDB_INTERNAL, check);
}

static void testName(CFStringRef name)
{
    CFHostRef host = CFHostCreateWithName(NULL, name);
    int calls = 0;
    CFHostClientContext context = {0, &calls, NULL, NULL, NULL};

    EXPECT(host, "create a host from a name alone");
    if (!host)
        return;

    checkRefused(host, "a blocking names lookup of a name-only host is refused");
    CFRelease(host);

    host = CFHostCreateWithName(NULL, name);
    EXPECT(CFHostSetClient(host, hostCallback, &context), "install names callback");
    CFHostScheduleWithRunLoop(host, CFRunLoopGetCurrent(), NAME_MODE);
    checkRefused(host, "an asynchronous names lookup of a name-only host is refused");
    CFRunLoopRunInMode(NAME_MODE, 0.6, false);
    EXPECT(calls == 0, "a refused lookup calls nothing");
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
