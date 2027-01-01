// Copyright (C) 2026 Lubos Dolezel
//
// CFNetServiceBrowser results: a service registered by another process with CFNetServiceRegister is
// reported to a browser as found (and, when that process goes away, as removed), and a search for
// domains reports the local domain. Needs a DNS-SD daemon that talks to a network (the host's Avahi
// in Darling) or at least serves the clients of the machine.
// usage: cfnetservicebrowser-results

#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <CoreServices/CoreServices.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int failures = 0;
static int found = 0, removed = 0, domain_local = 0, domain_flag_ok = 1;
static char want_name[64];

#define EXPECT(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); failures++; } } while (0)

static void servicesCallback(CFNetServiceBrowserRef browser, CFOptionFlags flags, CFTypeRef what, CFStreamError *error, void *info)
{
    if (what == NULL || error->error != 0)
        return;
    if (flags & kCFNetServiceFlagIsDomain)
        return;
    CFNetServiceRef service = (CFNetServiceRef)what;
    char name[256] = "", type[256] = "", domain[256] = "";
    CFStringGetCString(CFNetServiceGetName(service), name, sizeof name, kCFStringEncodingUTF8);
    CFStringGetCString(CFNetServiceGetType(service), type, sizeof type, kCFStringEncodingUTF8);
    CFStringGetCString(CFNetServiceGetDomain(service), domain, sizeof domain, kCFStringEncodingUTF8);
    if (strcmp(name, want_name) != 0)
        return;
    EXPECT(strcmp(type, "_cfnetresults._tcp.") == 0, "the type of a found service");
    EXPECT(strcmp(domain, "local.") == 0, "the domain of a found service");
    if (flags & kCFNetServiceFlagRemove)
        removed++;
    else
        found++;
}

static void domainsCallback(CFNetServiceBrowserRef browser, CFOptionFlags flags, CFTypeRef what, CFStreamError *error, void *info)
{
    if (what == NULL || error->error != 0)
        return;
    if (!(flags & kCFNetServiceFlagIsDomain))
        domain_flag_ok = 0;
    char domain[256] = "";
    CFStringGetCString((CFStringRef)what, domain, sizeof domain, kCFStringEncodingUTF8);
    if (strcmp(domain, "local.") == 0 && !(flags & kCFNetServiceFlagRemove))
        domain_local++;
}

static void runUntil(int *counter, int want, double seconds)
{
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + seconds;
    while (*counter < want && CFAbsoluteTimeGetCurrent() < end)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
}

static void registerCallback(CFNetServiceRef service, CFStreamError *error, void *info)
{
}

static void registerInChild(int ready_fd, int stop_fd)
{
    CFStringRef name = CFStringCreateWithCString(NULL, want_name, kCFStringEncodingUTF8);
    CFNetServiceRef service = CFNetServiceCreate(NULL, CFSTR("local."), CFSTR("_cfnetresults._tcp"), name, 4343);
    CFStreamError error;
    CFNetServiceClientContext context = { 0, NULL, NULL, NULL, NULL };
    if (!CFNetServiceSetClient(service, registerCallback, &context))
        _exit(2);
    CFNetServiceScheduleWithRunLoop(service, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    if (!CFNetServiceRegisterWithOptions(service, 0, &error))
        _exit(2);
    write(ready_fd, "r", 1);
    char b;
    read(stop_fd, &b, 1);
    CFNetServiceCancel(service);
    _exit(0);
}

int main(void)
{
    int ready[2], stop[2];
    snprintf(want_name, sizeof want_name, "cfnet-results-%d", (int)getpid());
    pipe(ready);
    pipe(stop);
    pid_t child = fork(); // before anything in this process has started a CoreFoundation thread
    if (child == 0)
        registerInChild(ready[1], stop[0]);
    char b;
    EXPECT(read(ready[0], &b, 1) == 1, "the registering process failed");

    CFNetServiceClientContext context = { 0, NULL, NULL, NULL, NULL };
    CFStreamError error = { 0, 0 };
    CFNetServiceBrowserRef browser = CFNetServiceBrowserCreate(NULL, servicesCallback, &context);
    EXPECT(browser != NULL, "create the browser");
    if (browser == NULL)
        return 1;
    CFNetServiceBrowserScheduleWithRunLoop(browser, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    EXPECT(CFNetServiceBrowserSearchForServices(browser, CFSTR("local."), CFSTR("_cfnetresults._tcp"), &error), "search for services");
    runUntil(&found, 1, 20);
    EXPECT(found >= 1, "the registered service was not found");

    write(stop[1], "x", 1);
    waitpid(child, NULL, 0);
    runUntil(&removed, 1, 20);
    EXPECT(removed >= 1, "the removal of the service was not reported");
    CFNetServiceBrowserStopSearch(browser, &error);
    CFNetServiceBrowserInvalidate(browser);
    CFRelease(browser);

    CFNetServiceBrowserRef dbrowser = CFNetServiceBrowserCreate(NULL, domainsCallback, &context);
    CFNetServiceBrowserScheduleWithRunLoop(dbrowser, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    EXPECT(CFNetServiceBrowserSearchForDomains(dbrowser, false, &error), "search for domains");
    runUntil(&domain_local, 1, 20);
    EXPECT(domain_local >= 1, "the local domain was not reported");
    EXPECT(domain_flag_ok, "a domain result without the IsDomain flag");
    CFNetServiceBrowserStopSearch(dbrowser, &error);
    CFNetServiceBrowserInvalidate(dbrowser);
    CFRelease(dbrowser);

    if (failures)
        return 1;
    printf("PASS\n");
    return 0;
}
