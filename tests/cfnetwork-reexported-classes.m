// CFNetwork exports NSHost, NSNetService and NSNetServiceBrowser, as on macOS. Link with -framework CFNetwork
// ahead of -framework Foundation, so that the class references bind to CFNetwork; without the exports the link
// (with Foundation left out) or the two-level lookup at load fails. Exits non-zero on failure.
#import <Foundation/Foundation.h>
#include <stdio.h>

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    int failures = 0;
    Class classes[] = {[NSHost class], [NSNetService class], [NSNetServiceBrowser class]};
    const char *names[] = {"NSHost", "NSNetService", "NSNetServiceBrowser"};

    for (int i = 0; i < 3; i++)
    {
        if (classes[i] == Nil || classes[i] != NSClassFromString([NSString stringWithUTF8String:names[i]]))
        {
            printf("FAIL %s\n", names[i]);
            failures++;
        }
    }

    printf("%s\n", failures ? "FAILED" : "PASSED");
    [pool drain];
    return failures;
}
