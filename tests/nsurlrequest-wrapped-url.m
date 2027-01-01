// CFLAGS: -framework Foundation
// Copyright (C) 2027 Darling contributors
//
// WebKit's archiver delegate writes an NSURL subclass in place of each URL and its unarchiver delegate unwraps it,
// also inside requests and responses, decoded strictly. A strict unarchiver accepts the wrapper only if the caller
// allowed it. Needs Foundation's -archiver:willEncodeObject: and -decodeBytesWithReturnedLength:. Manual reference
// counting.
#import <Foundation/Foundation.h>
#include <stdio.h>

@interface NSKeyedUnarchiver (StrictSPI)
- (void)_enableStrictSecureDecodingMode;
@end

static int failures;

static void expect(BOOL ok, const char *what)
{
    if (!ok)
    {
        failures++;
        printf("FAIL %s\n", what);
    }
}

@interface Wrapper : NSURL <NSSecureCoding> { @public NSURL *wrapped; } @end
@implementation Wrapper
+ (BOOL)supportsSecureCoding { return YES; }
- (id)initWithURL:(NSURL *)url
{
    if ((self = [super initWithString:@""]))
        wrapped = [url retain];
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder
{
    NSData *bytes = [[wrapped absoluteString] dataUsingEncoding:NSUTF8StringEncoding];
    [coder encodeBytes:[bytes bytes] length:[bytes length]];
}
- (id)initWithCoder:(NSCoder *)coder
{
    if ((self = [super initWithString:@""]))
    {
        NSUInteger length = 0;
        void *bytes = [coder decodeBytesWithReturnedLength:&length];
        NSString *string = [[[NSString alloc] initWithBytes:bytes length:length
                                                   encoding:NSUTF8StringEncoding] autorelease];
        wrapped = [[NSURL alloc] initWithString:string];
    }
    return self;
}
- (void)dealloc
{
    [wrapped release];
    [super dealloc];
}
@end

@interface Delegate : NSObject <NSKeyedArchiverDelegate, NSKeyedUnarchiverDelegate> { @public BOOL notAURL; } @end
@implementation Delegate
- (id)archiver:(NSKeyedArchiver *)archiver willEncodeObject:(id)object
{
    if (![object isKindOfClass:[NSURL class]])
        return object;
    return [[[Wrapper alloc] initWithURL:object] autorelease];
}
// The delegate takes over the reference to object and returns one of its own.
- (id)unarchiver:(NSKeyedUnarchiver *)unarchiver didDecodeObject:(id)object
{
    if (![object isKindOfClass:[Wrapper class]])
        return object;
    id result = notAURL ? (id)[@"not a URL" copy] : [((Wrapper *)object)->wrapped retain];
    [object release];
    return result;
}
@end

static NSData *archive(id object)
{
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    NSKeyedArchiver *archiver = [[[NSKeyedArchiver alloc] initRequiringSecureCoding:YES] autorelease];
    [archiver setDelegate:delegate];
    [archiver encodeObject:object forKey:NSKeyedArchiveRootObjectKey];
    [archiver finishEncoding];
    [archiver setDelegate:nil];
    return [archiver encodedData];
}

// Decodes strictly with the classes WebKit allows for requests, and the wrapper only if allowWrapper. nil if refused.
static id decode(NSData *data, Class root, BOOL allowWrapper, BOOL notAURL)
{
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    delegate->notAURL = notAURL;
    NSKeyedUnarchiver *unarchiver = [[[NSKeyedUnarchiver alloc] initForReadingFromData:data error:NULL] autorelease];
    [unarchiver setDecodingFailurePolicy:NSDecodingFailurePolicyRaiseException];
    [unarchiver setDelegate:delegate];
    [unarchiver _enableStrictSecureDecodingMode];
    NSMutableSet *allowed = [NSMutableSet setWithObjects:root, [NSMutableString class], [NSMutableArray class],
        [NSMutableDictionary class], [NSMutableData class], nil];
    if (allowWrapper)
        [allowed addObject:[Wrapper class]];
    id result = nil;
    @try
    {
        result = [unarchiver decodeObjectOfClasses:allowed forKey:NSKeyedArchiveRootObjectKey];
    }
    @catch (NSException *exception)
    {
        expect([[exception name] isEqualToString:NSInvalidUnarchiveOperationException], "refused, not crashed");
    }
    [unarchiver finishDecoding];
    [unarchiver setDelegate:nil];
    return result;
}

static BOOL isPlain(NSURL *url, NSURL *wanted)
{
    return [url isEqual:wanted] && ![url isKindOfClass:[Wrapper class]];
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSURL *url = [NSURL URLWithString:@"https://example.org/a%20b?q=1"];
    NSURL *main = [NSURL URLWithString:@"https://example.org/"];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setMainDocumentURL:main];
    NSData *data = archive(request);
    NSMutableURLRequest *result = decode(data, [NSMutableURLRequest class], YES, NO);
    expect(isPlain([result URL], url) && isPlain([result mainDocumentURL], main), "request");
    expect(decode(data, [NSMutableURLRequest class], NO, NO) == nil, "request, wrapper not allowed");
    expect(decode(data, [NSMutableURLRequest class], YES, YES) == nil, "request, not a URL after replacement");

    NSURLResponse *responses[] = {
        [[[NSURLResponse alloc] initWithURL:url MIMEType:@"text/plain" expectedContentLength:3
                           textEncodingName:nil] autorelease],
        [[[NSHTTPURLResponse alloc] initWithURL:url statusCode:200 HTTPVersion:@"HTTP/1.1"
                                   headerFields:[NSDictionary dictionary]] autorelease],
    };
    for (int i = 0; i < 2; i++)
    {
        Class class = i == 0 ? [NSURLResponse class] : [NSHTTPURLResponse class];
        data = archive(responses[i]);
        NSURLResponse *response = decode(data, class, YES, NO);
        expect(isPlain([response URL], url), "response");
        expect(decode(data, class, NO, NO) == nil, "response, wrapper not allowed");
        expect(decode(data, class, YES, YES) == nil, "response, not a URL after replacement");
    }

    [pool drain];
    printf(failures ? "%d FAILURES\n" : "PASS\n", failures);
    return failures != 0;
}
