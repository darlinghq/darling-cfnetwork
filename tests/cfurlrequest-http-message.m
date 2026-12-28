// Requests made from an HTTP message, and the functions that change their header fields:
// - the request has the message's URL, method, version, fields and body, and the policy, timeout and main document
//   given; a message without a URL gives a request without one;
// - its fields can be changed, whichever function made it;
// - setting a field replaces its value whatever the case of its name, and NULL removes it;
// - appending joins the values with a comma, and appending NULL removes the field;
// - setting several fields leaves the others alone;
// - cookies are handled until that is turned off.
// The functions are private, so they are declared here.
#import <Foundation/Foundation.h>
#import <CFNetwork/CFNetwork.h>
#include <dlfcn.h>
#include <stdio.h>

typedef const struct _CFURLRequest *CFURLRequestRef;

extern CFURLRequestRef CFURLRequestCreateHTTPRequest(CFAllocatorRef, CFHTTPMessageRef, CFArrayRef, int, CFTimeInterval, CFURLRef);
extern CFURLRequestRef CFURLRequestCreateMutableHTTPRequest(CFAllocatorRef, CFHTTPMessageRef, CFArrayRef, int, CFTimeInterval, CFURLRef);
extern CFStringRef CFURLRequestCopyHTTPHeaderFieldValue(CFURLRequestRef, CFStringRef);
extern void CFURLRequestSetHTTPHeaderFieldValue(CFURLRequestRef, CFStringRef, CFStringRef);
extern void CFURLRequestAppendHTTPHeaderFieldValue(CFURLRequestRef, CFStringRef, CFStringRef);
extern void CFURLRequestSetMultipleHTTPHeaderFields(CFURLRequestRef, CFDictionaryRef);
extern void CFURLRequestSetShouldHandleHTTPCookies(CFURLRequestRef, Boolean);

@interface NSURLRequest (Private)
- (id)_initWithCFURLRequest:(CFURLRequestRef)request;
@end

static int failures;
#define CHECK(cond, what) do { if (!(cond)) { printf("FAIL: %s\n", what); failures++; } else printf("PASS: %s\n", what); } while (0)

static NSURLRequest *asNS(CFURLRequestRef request)
{
    return [[[NSURLRequest alloc] _initWithCFURLRequest:request] autorelease];
}

static BOOL fieldIs(CFURLRequestRef request, NSString *field, NSString *expected)
{
    NSString *value = [(id)CFURLRequestCopyHTTPHeaderFieldValue(request, (CFStringRef)field) autorelease];
    return value == expected || [value isEqual:expected];
}

int main(void)
{
    @autoreleasepool
    {
        NSURL *url = [NSURL URLWithString:@"http://example.org/page?query"];
        NSURL *mainURL = [NSURL URLWithString:@"http://main.example.org/"];
        NSData *body = [@"abc" dataUsingEncoding:NSUTF8StringEncoding];
        CFHTTPMessageRef message = CFHTTPMessageCreateRequest(NULL, CFSTR("PUT"), (CFURLRef)url, kCFHTTPVersion1_1);
        CFHTTPMessageSetHeaderFieldValue(message, CFSTR("X-One"), CFSTR("1"));

        CFURLRequestRef bare = CFURLRequestCreateHTTPRequest(NULL, message, NULL, 1, 33.0, NULL);
        CHECK(asNS(bare).HTTPBody == nil, "no body in the message, none in the request");
        CHECK(asNS(bare).mainDocumentURL == nil, "no main document unless given");

        CFHTTPMessageSetBody(message, (CFDataRef)body);
        for (int i = 0; i < 2; i++)
        {
            CFURLRequestRef made = (i ? CFURLRequestCreateMutableHTTPRequest : CFURLRequestCreateHTTPRequest)(NULL, message, NULL, 1, 33.0, (CFURLRef)mainURL);
            printf("%s request\n", i ? "mutable" : "plain");
            CHECK([asNS(made).URL isEqual:url], "URL");
            CHECK([asNS(made).HTTPMethod isEqual:@"PUT"], "method");
            CHECK(fieldIs(made, @"X-One", @"1"), "header field");
            CHECK(asNS(made).allHTTPHeaderFields.count == 1, "no other field");
            CHECK([asNS(made).HTTPBody isEqual:body], "body");
            CHECK(asNS(made).cachePolicy == NSURLRequestReloadIgnoringLocalCacheData, "cache policy");
            CHECK(asNS(made).timeoutInterval == 33.0, "timeout");
            CHECK([asNS(made).mainDocumentURL isEqual:mainURL], "main document");
            CFRelease(made);
        }

        CFURLRequestSetHTTPHeaderFieldValue(bare, CFSTR("X-One"), CFSTR("9"));
        CHECK(fieldIs(bare, @"X-One", @"9"), "the fields of a plain request can be changed");
        CFHTTPMessageRef old = CFHTTPMessageCreateRequest(NULL, CFSTR("GET"), (CFURLRef)url, kCFHTTPVersion1_0);
        CFURLRequestRef oldRequest = CFURLRequestCreateHTTPRequest(NULL, old, NULL, 0, 60.0, NULL);
        // Darling has the first of these two functions, macOS the second.
        CFStringRef (*copyVersion)(CFURLRequestRef) = (CFStringRef (*)(CFURLRequestRef))dlsym(RTLD_DEFAULT, "CFURLRequestCopyHTTPVersion");
        CFHTTPMessageRef (*copyMessage)(CFURLRequestRef) = (CFHTTPMessageRef (*)(CFURLRequestRef))dlsym(RTLD_DEFAULT, "CFURLRequestCopyHTTPRequest");
        CFStringRef version = copyVersion ? copyVersion(oldRequest) : CFHTTPMessageCopyVersion((CFHTTPMessageRef)[(id)copyMessage(oldRequest) autorelease]);
        CHECK([[(id)version autorelease] isEqual:(id)kCFHTTPVersion1_0], "HTTP version");
        CFRelease(oldRequest);
        CFRelease(old);

        CFURLRequestRef request = CFURLRequestCreateMutableHTTPRequest(NULL, message, NULL, 0, 60.0, NULL);
        CHECK(fieldIs(request, @"X-Two", nil), "a field that is not there is NULL");
        CFURLRequestSetHTTPHeaderFieldValue(request, CFSTR("x-one"), CFSTR("2"));
        CHECK(fieldIs(request, @"X-One", @"2"), "setting replaces, whatever the case");
        CHECK(asNS(request).allHTTPHeaderFields.count == 1, "and adds no second field");
        CFURLRequestSetHTTPHeaderFieldValue(request, CFSTR("X-One"), NULL);
        CHECK(fieldIs(request, @"X-One", nil), "NULL removes the field");
        CFURLRequestSetHTTPHeaderFieldValue(request, CFSTR("X-One"), NULL);
        CHECK(fieldIs(request, @"X-One", nil), "and may do so again");
        CFURLRequestSetHTTPHeaderFieldValue(request, CFSTR("X-One"), CFSTR(""));
        CHECK(fieldIs(request, @"X-One", @""), "an empty value is kept");
        CFURLRequestSetHTTPHeaderFieldValue(request, CFSTR("X-One"), NULL);

        CFURLRequestAppendHTTPHeaderFieldValue(request, CFSTR("X-One"), CFSTR("1"));
        CHECK(fieldIs(request, @"X-One", @"1"), "appending adds a missing field");
        CFURLRequestAppendHTTPHeaderFieldValue(request, CFSTR("x-one"), CFSTR("2"));
        CHECK(fieldIs(request, @"X-One", @"1,2"), "appending joins with a comma");
        CFURLRequestSetMultipleHTTPHeaderFields(request, (CFDictionaryRef)@{@"X-Two": @"b", @"X-Three": @"c"});
        CFURLRequestSetMultipleHTTPHeaderFields(request, (CFDictionaryRef)@{@"x-two": @"bb"});
        CHECK(fieldIs(request, @"X-One", @"1,2"), "setting several leaves the others alone");
        CHECK(fieldIs(request, @"X-Two", @"bb"), "setting several replaces");
        CHECK(fieldIs(request, @"X-Three", @"c"), "setting several adds");
        CFURLRequestAppendHTTPHeaderFieldValue(request, CFSTR("X-One"), NULL);
        CHECK(fieldIs(request, @"X-One", nil), "appending NULL removes the field");

        CFHTTPMessageRef empty = CFHTTPMessageCreateEmpty(NULL, true);
        CFURLRequestRef fromEmpty = CFURLRequestCreateHTTPRequest(NULL, empty, NULL, 0, 60.0, NULL);
        CHECK(fromEmpty != NULL && asNS(fromEmpty).URL == nil, "an empty message gives a request without a URL");
        CFRelease(fromEmpty);
        CFRelease(empty);

        CHECK(asNS(request).HTTPShouldHandleCookies, "cookies are handled at first");
        CFURLRequestSetShouldHandleHTTPCookies(request, false);
        CHECK(!asNS(request).HTTPShouldHandleCookies, "turned off");
        CFURLRequestSetShouldHandleHTTPCookies(request, true);
        CHECK(asNS(request).HTTPShouldHandleCookies, "turned on");
        CFRelease(request);
        CFRelease(bare);
        CFRelease(message);
    }
    printf("%s\n", failures ? "FAILED" : "ALL PASS");
    return failures != 0;
}
