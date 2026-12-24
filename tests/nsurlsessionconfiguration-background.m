// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: +backgroundSessionConfigurationWithIdentifier: and its deprecated name
// +backgroundSessionConfiguration: give a configuration with that identifier that sends launch
// events, as documented, and keeps the identifier through copy. Default and ephemeral
// configurations have no identifier.
#import <Foundation/Foundation.h>
#include <stdio.h>

static int failures;
static void expect(BOOL condition, const char *label)
{
    printf("%s %s\n", condition ? "PASS" : "FAIL", label);
    failures += !condition;
}

int main(void)
{
    @autoreleasepool {
        NSURLSessionConfiguration *background = [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:@"org.example.transfers"];
        expect(background != nil, "a background configuration is made");
        expect([[background identifier] isEqualToString:@"org.example.transfers"], "it has the identifier");
        expect([background sessionSendsLaunchEvents], "it sends launch events by default");
        expect([[[[background copy] autorelease] identifier] isEqualToString:@"org.example.transfers"], "a copy keeps the identifier");
        NSURLSessionConfiguration *old = [NSURLSessionConfiguration backgroundSessionConfiguration:@"org.example.old"];
        expect([[old identifier] isEqualToString:@"org.example.old"], "the deprecated name gives the same");
        expect([[NSURLSessionConfiguration defaultSessionConfiguration] identifier] == nil, "a default configuration has no identifier");
        expect([[NSURLSessionConfiguration ephemeralSessionConfiguration] identifier] == nil, "an ephemeral configuration has no identifier");
    }
    return failures ? 1 : 0;
}
