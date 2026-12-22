// A Cookie header set on a request is sent instead of the stored cookies.
// Pass the port of cfurlconnection-test-server.py on localhost.
#import <Foundation/Foundation.h>
#include <stdio.h>

static NSString *sentCookie(NSString *port, NSString *path, NSString *field, BOOL handleCookies)
{
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%@%@", port, path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:5.0];
    [request setHTTPShouldHandleCookies:handleCookies];
    if (field != nil)
        [request setValue:@"mine=2" forHTTPHeaderField:field];
    NSData *body = [NSURLConnection sendSynchronousRequest:request returningResponse:NULL error:NULL];
    return body != nil ? [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] autorelease] : nil;
}

int main(int argc, char **argv)
{
    if (argc != 2)
        return 2;
    int failures = 0;

    @autoreleasepool {
        NSString *port = [NSString stringWithUTF8String:argv[1]];
        [[NSHTTPCookieStorage sharedHTTPCookieStorage] setCookie:[NSHTTPCookie cookieWithProperties:
            @{ NSHTTPCookieName: @"stored", NSHTTPCookieValue: @"1", NSHTTPCookieDomain: @"127.0.0.1", NSHTTPCookiePath: @"/" }]];
        struct { NSString *field; BOOL handle; NSString *expected; } cases[] = {
            { nil, YES, @"stored=1" },
            { @"Cookie", YES, @"mine=2" },
            { @"cookie", YES, @"mine=2" },
            { @"Cookie", NO, @"mine=2" },
        };
        for (int i = 0; i < 4; i++) {
            NSString *sent = sentCookie(port, @"/sent-cookie", cases[i].field, cases[i].handle);
            if (![sent isEqualToString:cases[i].expected]) {
                fprintf(stderr, "FAIL case %d: sent \"%s\"\n", i, sent.UTF8String);
                failures++;
            }
        }
    }
    printf(failures == 0 ? "PASS\n" : "failures\n");
    return failures != 0;
}
