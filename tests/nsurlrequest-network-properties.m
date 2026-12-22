// Guest test: NSURLRequest allowsPersistentDNS and assumesHTTP3Capable default
// to NO, cookiePartitionIdentifier to nil. All can be set on a mutable request,
// survive copy and mutableCopy, take part in equality and round trip through
// keyed archiving. An archive without them gives the defaults, and one with a
// number as the partition identifier is rejected.
#import <Foundation/Foundation.h>
#include <stdio.h>

// Declared here so that the test builds against older Foundation headers too.
@interface NSURLRequest (NetworkPropertiesTest)
- (BOOL)allowsPersistentDNS;
- (BOOL)assumesHTTP3Capable;
- (NSString *)cookiePartitionIdentifier;
@end

@interface NSMutableURLRequest (NetworkPropertiesTest)
- (void)setAllowsPersistentDNS:(BOOL)allow;
- (void)setAssumesHTTP3Capable:(BOOL)capable;
- (void)setCookiePartitionIdentifier:(NSString *)identifier;
@end

static int failures;
static void expect(BOOL condition, NSString *label)
{
    printf("%s %s\n", condition ? "PASS" : "FAIL", [label UTF8String]);
    failures += !condition;
}

static NSURLRequest *roundTrip(NSURLRequest *request)
{
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject: request requiringSecureCoding: YES error: NULL];
    return [NSKeyedUnarchiver unarchivedObjectOfClass: [NSURLRequest class] fromData: data error: NULL];
}

// The secure archive of the request, changed by the block, decoded again.
static NSURLRequest *decodeEdited(NSURLRequest *request, void (^edit)(NSMutableArray *objects))
{
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject: request requiringSecureCoding: YES error: NULL];
    NSMutableDictionary *archive = [NSPropertyListSerialization propertyListWithData: data
        options: NSPropertyListMutableContainersAndLeaves format: NULL error: NULL];
    edit([archive objectForKey: @"$objects"]);
    data = [NSPropertyListSerialization dataWithPropertyList: archive format: NSPropertyListBinaryFormat_v1_0 options: 0 error: NULL];
    return [NSKeyedUnarchiver unarchivedObjectOfClass: [NSURLRequest class] fromData: data error: NULL];
}

static BOOL allDefault(NSURLRequest *r)
{
    return r != nil && ![r allowsPersistentDNS] && ![r assumesHTTP3Capable] &&
        [r cookiePartitionIdentifier] == nil;
}

static BOOL allSet(NSURLRequest *r)
{
    return [r allowsPersistentDNS] && [r assumesHTTP3Capable] &&
        [[r cookiePartitionIdentifier] isEqualToString: @"site"];
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSURL *url = [NSURL URLWithString: @"http://example.test/"];

    NSURLRequest *plain = [NSURLRequest requestWithURL: url];
    expect(allDefault(plain), @"defaults");

    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL: url];
    expect(allDefault(r), @"mutable request defaults");

    [r setAllowsPersistentDNS: YES];
    expect([r allowsPersistentDNS] && ![r assumesHTTP3Capable], @"persistent DNS is set alone");
    expect(![r isEqual: plain], @"persistent DNS counts in equality");
    [r setAllowsPersistentDNS: NO];
    [r setAssumesHTTP3Capable: YES];
    expect([r assumesHTTP3Capable] && ![r allowsPersistentDNS], @"HTTP/3 is set alone");
    expect(![r isEqual: plain], @"HTTP/3 counts in equality");
    [r setAssumesHTTP3Capable: NO];
    NSMutableString *partition = [NSMutableString stringWithString: @"site"];
    [r setCookiePartitionIdentifier: partition];
    [partition appendString: @"-changed"];
    expect([[r cookiePartitionIdentifier] isEqualToString: @"site"], @"partition identifier is copied");
    expect(![r isEqual: plain], @"partition identifier counts in equality");
    [r setCookiePartitionIdentifier: nil];
    expect(allDefault(r) && [r isEqual: plain], @"all can be reset");

    [r setAllowsPersistentDNS: YES];
    [r setAssumesHTTP3Capable: YES];
    [r setCookiePartitionIdentifier: @"site"];
    NSURLRequest *copy = [[r copy] autorelease];
    expect(allSet(copy) && [copy isEqual: r], @"copy keeps the values");
    NSMutableURLRequest *mcopy = [[r mutableCopy] autorelease];
    expect(allSet(mcopy) && [mcopy isEqual: r], @"mutableCopy keeps the values");
    [mcopy setCookiePartitionIdentifier: nil];
    [mcopy setAllowsPersistentDNS: NO];
    expect(allSet(r), @"changing the copy leaves the original");

    NSURLRequest *back = roundTrip(r);
    expect(allSet(back) && [back isEqual: r], @"keyed archive round trip keeps the values");
    expect(allDefault(roundTrip(plain)), @"keyed archive round trip keeps the defaults");

    expect(allSet(decodeEdited(r, ^(NSMutableArray *objects) {})), @"an untouched rewritten archive decodes");
    __block NSUInteger removed = 0;
    NSURLRequest *old = decodeEdited(r, ^(NSMutableArray *objects) {
        for (id object in objects)
        {
            if (![object isKindOfClass: [NSMutableDictionary class]])
                continue;
            for (NSString *key in [NSArray arrayWithObjects: @"NS.allowsPersistentDNS", @"NS.assumesHTTP3Capable", @"NS.cookiePartitionIdentifier", nil])
            {
                removed += [object objectForKey: key] != nil;
                [object removeObjectForKey: key];
            }
        }
    });
    expect(removed == 3 && allDefault(old), @"an archive without the keys gives the defaults");
    __block BOOL replaced = NO;
    NSURLRequest *bad = decodeEdited(r, ^(NSMutableArray *objects) {
        NSUInteger index = [objects indexOfObject: @"site"];
        if (index != NSNotFound)
        {
            [objects replaceObjectAtIndex: index withObject: [NSNumber numberWithInt: 42]];
            replaced = YES;
        }
    });
    expect(replaced && bad == nil, @"a number as the partition identifier is rejected");

    [pool drain];
    return failures ? 1 : 0;
}
