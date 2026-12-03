#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <CoreServices/CoreServices.h>
#include <stdio.h>

// CFNetServiceBrowser: the life of a browser object (create, schedule, search, stop, invalidate) as the contract
// of CFNetServices.h describes it and as macOS 10.14.4 does it. A browser is created from a callback and a
// context (both required), at most one search runs, stopping a search tells the client once from its run loop,
// and an invalidated browser refuses searches. No network is needed: no service of the type is expected, and the
// results of the searches are not looked at.
// usage: cfnetservicebrowser-lifecycle

static int failures = 0;
static int stopCallbacks = 0;
static CFStreamError lastStopError;
static int retains = 0, releases = 0;

#define EXPECT(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); failures++; } } while (0)

static void callback(CFNetServiceBrowserRef browser, CFOptionFlags flags, CFTypeRef what, CFStreamError *error, void *info)
{
    // The end of a search is reported with no flags and no result, and the error that the stop had
    if (flags == 0 && what == NULL && error != NULL) {
        stopCallbacks++;
        lastStopError = *error;
    }
}

static const void *retainInfo(const void *info) { retains++; return info; }
static void releaseInfo(const void *info) { releases++; }

static void runLoop(double seconds)
{
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

int main(void)
{
    CFNetServiceClientContext context = { 0, (void *)0x1234, retainInfo, releaseInfo, NULL };
    CFStreamError error;

    EXPECT(CFNetServiceBrowserCreate(NULL, NULL, &context) == NULL, "no callback: NULL");
    EXPECT(CFNetServiceBrowserCreate(NULL, callback, NULL) == NULL, "no context: NULL");
    EXPECT(retains == 0, "a refused create does not retain the info");

    CFNetServiceBrowserRef browser = CFNetServiceBrowserCreate(NULL, callback, &context);
    EXPECT(browser != NULL, "create");
    if (browser == NULL)
        return 1;
    EXPECT(CFGetTypeID(browser) == CFNetServiceBrowserGetTypeID(), "type ID");
    EXPECT(retains == 1 && releases == 0, "the info is retained once");

    CFNetServiceBrowserScheduleWithRunLoop(browser, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    error.domain = 0; error.error = 0;
    EXPECT(CFNetServiceBrowserSearchForServices(browser, CFSTR("local."), CFSTR("_cfnetservicebrowsertest._tcp"), &error), "search for services");

    error.domain = 0; error.error = 0;
    EXPECT(!CFNetServiceBrowserSearchForServices(browser, CFSTR("local."), CFSTR("_cfnetservicebrowsertest2._tcp"), &error), "a second search is refused");
    EXPECT(error.domain == kCFStreamErrorDomainNetServices && error.error == kCFNetServicesErrorInProgress, "the refused search says in progress");
    EXPECT(!CFNetServiceBrowserSearchForDomains(browser, false, NULL), "a domain search while a search runs is refused");

    runLoop(0.3);
    error.domain = 7; error.error = -42;
    CFNetServiceBrowserStopSearch(browser, &error);
    EXPECT(error.domain == 7 && error.error == -42, "stop leaves the error as it is");
    EXPECT(stopCallbacks == 0, "the client is not told from inside the stop call");
    runLoop(0.3);
    EXPECT(stopCallbacks == 1, "the client is told once that the search ended");
    EXPECT(lastStopError.domain == 7 && lastStopError.error == -42, "with the error of the stop");
    runLoop(0.3);
    EXPECT(stopCallbacks == 1, "and only once");

    EXPECT(CFNetServiceBrowserSearchForDomains(browser, false, &error), "a search for domains after the stop");
    CFNetServiceBrowserStopSearch(browser, NULL);
    CFNetServiceBrowserStopSearch(browser, NULL); // no search is running: nothing happens
    runLoop(0.3);
    EXPECT(stopCallbacks == 2, "a stop without an error ends the search as well");
    EXPECT(lastStopError.domain == kCFStreamErrorDomainNetServices && lastStopError.error == kCFNetServicesErrorCancel, "the search was cancelled");
    CFNetServiceBrowserUnscheduleFromRunLoop(browser, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);

    CFNetServiceBrowserInvalidate(browser);
    CFNetServiceBrowserScheduleWithRunLoop(browser, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    error.domain = 0; error.error = 0;
    EXPECT(!CFNetServiceBrowserSearchForServices(browser, CFSTR("local."), CFSTR("_cfnetservicebrowsertest._tcp"), &error), "an invalidated browser refuses a search");
    EXPECT(error.domain == kCFStreamErrorDomainNetServices && error.error == kCFNetServicesErrorInvalid, "the refused search says invalid");
    CFNetServiceBrowserInvalidate(browser); // again: nothing happens
    CFRelease(browser);
    EXPECT(releases == 1, "the info is released once, with the browser");

    if (failures == 0)
        printf("PASS cfnetservicebrowser-lifecycle\n");
    return failures != 0;
}
