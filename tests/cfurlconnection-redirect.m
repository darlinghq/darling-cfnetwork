// What NSURLConnection sends after a redirect, how Location is resolved, and what a refused, cancelled or
// failed redirect delivers. CFURL's handling of the Location forms is expected to follow RFC 3986.
// Pass the port of cfurlconnection-test-server.py on localhost.
#import <Foundation/Foundation.h>
#include <stdio.h>

static int failures;

static void expect(BOOL ok, NSString *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what.UTF8String);
        failures++;
    }
}

static NSMutableURLRequest *requestFor(NSString *port, int code, NSString *target, NSString *method)
{
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%@/redirect?%d,%@", port, code, target]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:5.0];
    request.HTTPMethod = method;
    if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"]) {
        request.HTTPBody = [@"payload" dataUsingEncoding:NSUTF8StringEncoding];
        [request setValue:@"text/plain" forHTTPHeaderField:@"Content-Type"];
    }
    [request setValue:@"secret" forHTTPHeaderField:@"Authorization"];
    [request setValue:@"1" forHTTPHeaderField:@"X-Keep"];
    [request setValue:@"mine=1" forHTTPHeaderField:@"Cookie"];
    return request;
}

static NSString *string(NSData *data)
{
    return data != nil ? [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] : nil;
}

// Follows, refuses or cancels a redirect, and records what it was given.
@interface Watcher : NSObject <NSURLConnectionDelegate> {
@public
    BOOL refuse, cancel, done;
    NSInteger status, error;
    NSString *proposed;
    NSMutableData *body;
}
@end

@implementation Watcher
- (NSURLRequest *)connection:(NSURLConnection *)connection willSendRequest:(NSURLRequest *)request
    redirectResponse:(NSURLResponse *)response
{
    if (response == nil)
        return request;
    if (proposed == nil)
        proposed = [request.URL.absoluteString copy];
    if (cancel)
        [connection cancel];
    return refuse ? nil : request;
}
- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response
{
    status = [(NSHTTPURLResponse *)response statusCode];
}
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    [body appendData:data];
}
- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    done = YES;
}
- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)failure
{
    error = failure.code;
    done = YES;
}
@end

static Watcher *load(NSURLRequest *request, BOOL refuse, BOOL cancel, NSTimeInterval wait)
{
    Watcher *watcher = [[[Watcher alloc] init] autorelease];
    watcher->body = [NSMutableData data];
    watcher->refuse = refuse;
    watcher->cancel = cancel;
    [NSURLConnection connectionWithRequest:request delegate:watcher];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:wait];
    while (!watcher->done && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    return watcher;
}

static NSURLRequest *get(NSString *url)
{
    return [NSURLRequest requestWithURL:[NSURL URLWithString:url]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:5.0];
}

static void locations(NSString *port)
{
    NSString *host = [NSString stringWithFormat:@"http://127.0.0.1:%@", port];
    NSString *base = [host stringByAppendingString:@"/a/b/redirect?302,"];
    // encoded as in the query; a nil URL means no redirect is proposed
    struct { NSString *encoded, *url; NSInteger error; } cases[] = {
        { @"c", [host stringByAppendingString:@"/a/b/c"], 0 },
        { @"../../x", [host stringByAppendingString:@"/x"], 0 },
        { @"%3Fq", [host stringByAppendingString:@"/a/b/redirect?q"], 0 },
        { @"%23f", [base stringByAppendingString:@"%23f#f"], 0 },
        { @"", base, 0 },
        { [NSString stringWithFormat:@"//localhost:%@/x", port], [NSString stringWithFormat:@"http://localhost:%@/x", port], 0 },
        { @"%25zz", nil, NSURLErrorRedirectToNonExistentLocation },
        { @"a%20b", nil, NSURLErrorRedirectToNonExistentLocation },
        { @"mailto:x", @"mailto:x", 0 },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(*cases); i++) {
        Watcher *watcher = load(get([base stringByAppendingString:cases[i].encoded]), YES, NO, 10);
        expect(watcher->done && watcher->error == cases[i].error
            && (cases[i].url == nil ? watcher->proposed == nil : [watcher->proposed isEqualToString:cases[i].url]),
            [NSString stringWithFormat:@"Location %@: proposed %@, error %ld", cases[i].encoded, watcher->proposed,
                (long)watcher->error]);
    }
}

static void errors(NSString *port)
{
    NSString *base = [NSString stringWithFormat:@"http://127.0.0.1:%@/redirect?302", port];
    struct { NSString *tail; NSInteger error; } cases[] = {
        { @"", NSURLErrorRedirectToNonExistentLocation },
        { @",mailto:x", NSURLErrorUnsupportedURL },
        // a relative reference to itself is not seen as a loop and stops at the limit
        { @",", NSURLErrorHTTPTooManyRedirects },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(*cases); i++) {
        Watcher *watcher = load(get([base stringByAppendingString:cases[i].tail]), NO, NO, 10);
        expect(watcher->done && watcher->error == cases[i].error,
            [NSString stringWithFormat:@"error for \"%@\": %ld", cases[i].tail, (long)watcher->error]);
    }
}

static void cookies(NSString *port)
{
    [[NSHTTPCookieStorage sharedHTTPCookieStorage] setCookie:[NSHTTPCookie cookieWithProperties:
        @{ NSHTTPCookieName: @"stored", NSHTTPCookieValue: @"1", NSHTTPCookieDomain: @"127.0.0.1", NSHTTPCookiePath: @"/" }]];
    for (int handle = 0; handle < 2; handle++) {
        NSMutableURLRequest *request = [[get([NSString stringWithFormat:@"http://127.0.0.1:%@/redirect?302,/echo", port])
            mutableCopy] autorelease];
        request.HTTPShouldHandleCookies = handle;
        NSString *got = string([NSURLConnection sendSynchronousRequest:request returningResponse:NULL error:NULL]);
        expect([got isEqualToString:handle ? @"GET\n\n\n\n\nstored=1" : @"GET\n\n\n\n\n"],
            [NSString stringWithFormat:@"cookies %d: %@", handle, got]);
    }
}

// The redirect's target is in the cache. The server counts its requests, so another body means that the cache
// was not used and this case did not run.
static void cached(NSString *port)
{
    NSString *host = [NSString stringWithFormat:@"http://127.0.0.1:%@", port];
    NSURLRequest *target = [NSURLRequest requestWithURL:[NSURL URLWithString:[host stringByAppendingString:@"/cacheable"]]];
    NSString *first = string([NSURLConnection sendSynchronousRequest:target returningResponse:NULL error:NULL]);
    expect([first hasPrefix:@"cached body "], [NSString stringWithFormat:@"cacheable target: %@", first]);
    NSURLRequest *redirect = [NSURLRequest requestWithURL:
        [NSURL URLWithString:[host stringByAppendingString:@"/redirect?302,/cacheable"]]];
    Watcher *watcher = load(redirect, NO, NO, 10);
    expect(watcher->done && [string(watcher->body) isEqualToString:first],
        [NSString stringWithFormat:@"cached redirect: done %d, body %@", watcher->done, string(watcher->body)]);
}

int main(int argc, char **argv)
{
    if (argc != 2)
        return 2;

    @autoreleasepool {
        NSString *port = [NSString stringWithUTF8String:argv[1]];
        struct { int code; NSString *method, *expected; } cases[] = {
            { 301, @"POST", @"GET\n\n\nsecret\n1\nmine=1" },
            { 302, @"POST", @"GET\n\n\nsecret\n1\nmine=1" },
            { 303, @"PUT", @"GET\n\n\nsecret\n1\nmine=1" },
            { 302, @"PUT", @"PUT\npayload\ntext/plain\nsecret\n1\nmine=1" },
            { 307, @"POST", @"POST\npayload\ntext/plain\nsecret\n1\nmine=1" },
            { 308, @"POST", @"POST\npayload\ntext/plain\nsecret\n1\nmine=1" },
            { 308, @"GET", @"GET\n\n\nsecret\n1\nmine=1" },
            { 307, @"DELETE", @"DELETE\npayload\ntext/plain\nsecret\n1\nmine=1" },
        };
        for (size_t i = 0; i < sizeof(cases) / sizeof(*cases); i++) {
            NSString *got = string([NSURLConnection sendSynchronousRequest:
                requestFor(port, cases[i].code, @"/echo", cases[i].method) returningResponse:NULL error:NULL]);
            expect([got isEqualToString:cases[i].expected],
                [NSString stringWithFormat:@"%d %@: %@", cases[i].code, cases[i].method, got]);
        }

        // 303 keeps HEAD
        NSURLResponse *head = nil;
        [NSURLConnection sendSynchronousRequest:requestFor(port, 303, @"/echo", @"HEAD") returningResponse:&head error:NULL];
        NSString *sentMethod = [[(NSHTTPURLResponse *)head allHeaderFields] objectForKey:@"X-Method"];
        expect([sentMethod isEqualToString:@"HEAD"], [NSString stringWithFormat:@"303 HEAD: %@", sentMethod]);

        // another host: neither the credentials nor the application's cookie
        NSString *other = [NSString stringWithFormat:@"http://localhost:%@/echo", port];
        NSString *got = string([NSURLConnection sendSynchronousRequest:requestFor(port, 307, other, @"GET")
            returningResponse:NULL error:NULL]);
        expect([got isEqualToString:@"GET\n\n\n\n1\n"], [NSString stringWithFormat:@"other host: %@", got]);

        Watcher *watcher = load(requestFor(port, 302, @"/echo", @"GET"), YES, NO, 10);
        expect(watcher->done && watcher->status == 302 && [string(watcher->body) isEqualToString:@"moved it"],
            [NSString stringWithFormat:@"refused redirect: status %ld, body %@", (long)watcher->status, string(watcher->body)]);

        watcher = load(requestFor(port, 302, @"/echo", @"GET"), NO, YES, 2);
        expect(watcher->proposed != nil && !watcher->done && watcher->status == 0 && watcher->body.length == 0,
            [NSString stringWithFormat:@"cancelled redirect: status %ld, done %d", (long)watcher->status, watcher->done]);

        locations(port);
        errors(port);
        cookies(port);
        cached(port);
    }
    printf(failures == 0 ? "PASS\n" : "failures\n");
    return failures != 0;
}
