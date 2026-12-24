// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: +[NSURLProtocol _protocolClassForRequest:skipAppSSO:], the variant of +_protocolClassForRequest: that
// WebKit uses to canonicalize URLs, finds the same class: a registered protocol class for a request it accepts, and
// Nil for a scheme no protocol accepts, whatever skipAppSSO is. (macOS 10.14.4 has only +_protocolClassForRequest:,
// which answers so for these requests.) No ARC.
#import <Foundation/Foundation.h>
#include <stdio.h>

@interface NSURLProtocol (ProtocolClassSPI)
+ (Class)_protocolClassForRequest:(NSURLRequest *)request;
+ (Class)_protocolClassForRequest:(NSURLRequest *)request skipAppSSO:(BOOL)skipAppSSO;
@end

@interface TestProtocol : NSURLProtocol
@end

@implementation TestProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request
{
    return [[[request URL] scheme] isEqualToString:@"darlingtest"];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request
{
    return request;
}
@end

static int failures;

#define CHECK(c) do { if (!(c)) { printf("FAIL: %s (line %d)\n", #c, __LINE__); failures++; } } while (0)

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSURLRequest *mine = [NSURLRequest requestWithURL:[NSURL URLWithString:@"darlingtest://x"]];
    NSURLRequest *unknown = [NSURLRequest requestWithURL:[NSURL URLWithString:@"nosuchscheme://x"]];

    CHECK([NSURLProtocol respondsToSelector:@selector(_protocolClassForRequest:skipAppSSO:)]);
    [NSURLProtocol registerClass:[TestProtocol class]];
    CHECK([NSURLProtocol _protocolClassForRequest:mine] == [TestProtocol class]);
    CHECK([NSURLProtocol _protocolClassForRequest:mine skipAppSSO:YES] == [TestProtocol class]);
    CHECK([NSURLProtocol _protocolClassForRequest:mine skipAppSSO:NO] == [TestProtocol class]);
    CHECK([NSURLProtocol _protocolClassForRequest:unknown] == Nil);
    CHECK([NSURLProtocol _protocolClassForRequest:unknown skipAppSSO:YES] == Nil);
    CHECK([NSURLProtocol _protocolClassForRequest:unknown skipAppSSO:NO] == Nil);
    [NSURLProtocol unregisterClass:[TestProtocol class]];

    [pool release];
    printf(failures == 0 ? "PASS\n" : "FAIL: %d\n", failures);
    return failures != 0;
}
