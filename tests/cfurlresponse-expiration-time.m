// CFURLResponseGetExpirationTime: when a response stops being fresh.
// - max-age counts from the Date field, or from now without one, less the Age field; it wins over Expires;
// - without either, a tenth of the time since Last-Modified;
// - no-cache, must-revalidate, a max-age that is no number, a time in the past and no information at all give the time
//   the response was made;
// - s-maxage and no-store have no effect;
// - a response that is not an HTTP one never expires.
// The function is private, so it is declared here.
#import <Foundation/Foundation.h>
#import <CFNetwork/CFNetwork.h>
#include <float.h>
#include <math.h>
#include <stdio.h>

typedef const struct _CFURLResponse *CFURLResponseRef;
extern CFAbsoluteTime CFURLResponseGetExpirationTime(CFURLResponseRef);

@interface NSURLResponse (Private)
- (CFURLResponseRef)_CFURLResponse;
@end

static int failures;

static NSString *httpDate(NSTimeInterval fromNow)
{
    NSDateFormatter *formatter = [[[NSDateFormatter alloc] init] autorelease];
    formatter.locale = [[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSinceNow:fromNow]];
}

// The dates have whole seconds, so the result may be off by a little more than one.
static void checkExpiry(const char *what, NSDictionary *fields, NSTimeInterval expected)
{
    NSURL *url = [NSURL URLWithString:@"http://example.org/page"];
    NSHTTPURLResponse *response = [[[NSHTTPURLResponse alloc] initWithURL:url statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:fields] autorelease];
    double left = CFURLResponseGetExpirationTime([response _CFURLResponse]) - CFAbsoluteTimeGetCurrent();
    BOOL ok = fabs(left - expected) < 3;
    printf("%s: %s (expected %.0f, got %.1f)\n", ok ? "PASS" : "FAIL", what, expected, left);
    failures += !ok;
}

int main(void)
{
    @autoreleasepool
    {
        checkExpiry("no information", @{}, 0);
        checkExpiry("Expires", @{@"Expires": httpDate(600)}, 600);
        checkExpiry("Expires with an older Date", @{@"Expires": httpDate(600), @"Date": httpDate(-100)}, 600);
        checkExpiry("Expires in the past", @{@"Expires": httpDate(-600)}, 0);
        checkExpiry("Expires that is no date", @{@"Expires": @"0"}, 0);
        checkExpiry("max-age", @{@"Cache-Control": @"max-age=500"}, 500);
        checkExpiry("max-age counts from Date", @{@"Cache-Control": @"max-age=500", @"Date": httpDate(-100)}, 400);
        checkExpiry("max-age wins over Expires", @{@"Cache-Control": @"max-age=500", @"Expires": httpDate(900), @"Date": httpDate(0)}, 500);
        checkExpiry("max-age less Age", @{@"Cache-Control": @"max-age=500", @"Date": httpDate(0), @"Age": @"50"}, 450);
        checkExpiry("max-age=0", @{@"Cache-Control": @"max-age=0"}, 0);
        checkExpiry("s-maxage has no effect", @{@"Cache-Control": @"s-maxage=300, max-age=500", @"Date": httpDate(0)}, 500);
        checkExpiry("no-cache", @{@"Cache-Control": @"no-cache", @"Expires": httpDate(600)}, 0);
        checkExpiry("no-cache wins over max-age", @{@"Cache-Control": @"no-cache, max-age=500"}, 0);
        checkExpiry("must-revalidate", @{@"Cache-Control": @"max-age=500, must-revalidate"}, 0);
        checkExpiry("proxy-revalidate has no effect", @{@"Cache-Control": @"max-age=500, proxy-revalidate"}, 500);
        checkExpiry("Pragma: no-cache", @{@"Pragma": @"NO-CACHE", @"Expires": httpDate(600)}, 0);
        checkExpiry("Pragma: no-cache wins over max-age", @{@"Pragma": @"no-cache", @"Cache-Control": @"max-age=500"}, 0);
        checkExpiry("another Pragma has no effect", @{@"Pragma": @"other", @"Expires": httpDate(600)}, 600);
        checkExpiry("max-age that is no number", @{@"Cache-Control": @"max-age=abc", @"Expires": httpDate(600)}, 0);
        checkExpiry("max-age with an empty value has no effect", @{@"Cache-Control": @"max-age= , public", @"Expires": httpDate(600)}, 600);
        checkExpiry("max-age without a value has no effect", @{@"Cache-Control": @"max-age", @"Last-Modified": httpDate(-1000), @"Date": httpDate(0)}, 100);
        checkExpiry("Expires that is no date, with Last-Modified", @{@"Expires": @"0", @"Last-Modified": httpDate(-1000), @"Date": httpDate(0)}, 100);
        checkExpiry("Age older than Date", @{@"Cache-Control": @"max-age=500", @"Date": httpDate(-50), @"Age": @"100"}, 400);
        checkExpiry("no-store has no effect", @{@"Cache-Control": @"no-store", @"Expires": httpDate(600)}, 600);
        checkExpiry("Last-Modified", @{@"Last-Modified": httpDate(-1000), @"Date": httpDate(0)}, 100);

        NSURLResponse *plain = [[[NSURLResponse alloc] initWithURL:[NSURL URLWithString:@"file:///page"] MIMEType:@"text/plain" expectedContentLength:1 textEncodingName:nil] autorelease];
        BOOL never = CFURLResponseGetExpirationTime([plain _CFURLResponse]) == DBL_MAX;
        printf("%s: a response that is not an HTTP one never expires\n", never ? "PASS" : "FAIL");
        failures += !never;
    }
    printf("%s\n", failures ? "FAILED" : "ALL PASS");
    return failures != 0;
}
