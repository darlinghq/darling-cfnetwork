// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: +[NSURLConnection canHandleRequest:] answers YES for the schemes the URL loading system loads itself
// (http, https, file, ftp, data, about) and NO for other schemes, whether or not an NSURLProtocol subclass is
// registered; a registered subclass adds the requests it accepts. Same results on macOS 26.7.3 (x86_64).
// WebKit's default policy delegate refuses a navigation (to about:blank, for a page loaded from a string) that
// this method does not accept. No ARC.
#import <Foundation/Foundation.h>
#include <stdio.h>

@interface CustomSchemeProtocol : NSURLProtocol
@end

@implementation CustomSchemeProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request
{
    return [[[request URL] scheme] isEqualToString:@"custom"];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request
{
    return request;
}
- (void)startLoading
{
}
- (void)stopLoading
{
}
@end

static int failed;

static void report(const char *name, BOOL ok)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok)
        failed = 1;
}

static BOOL canHandle(NSString *url)
{
    return [NSURLConnection canHandleRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:url]]];
}

static void checkSchemes(const char *phase, BOOL customRegistered)
{
    static NSString *const accepted[] = { @"http://example.com/", @"HTTPS://example.com/", @"file:///tmp/x",
        @"ftp://example.com/", @"data:text/plain,hi", @"about:blank", @"about:other" };
    static NSString *const refused[] = { @"applewebdata://page", @"unknown://x", @"mailto:a@example.com",
        @"blob:x" };
    char name[256];
    for (size_t idx = 0; idx < sizeof(accepted) / sizeof(accepted[0]); idx++) {
        snprintf(name, sizeof(name), "%s: %s is accepted", phase, [accepted[idx] UTF8String]);
        report(name, canHandle(accepted[idx]));
    }
    for (size_t idx = 0; idx < sizeof(refused) / sizeof(refused[0]); idx++) {
        snprintf(name, sizeof(name), "%s: %s is refused", phase, [refused[idx] UTF8String]);
        report(name, !canHandle(refused[idx]));
    }
    snprintf(name, sizeof(name), "%s: custom://x is %s", phase, customRegistered ? "accepted" : "refused");
    report(name, canHandle(@"custom://x") == customRegistered);
}

int main(void)
{
    @autoreleasepool {
        checkSchemes("no protocol registered", NO);
        [NSURLProtocol registerClass:[CustomSchemeProtocol class]];
        checkSchemes("custom protocol registered", YES);
        [NSURLProtocol unregisterClass:[CustomSchemeProtocol class]];
        checkSchemes("custom protocol unregistered", NO);
    }
    return failed;
}
