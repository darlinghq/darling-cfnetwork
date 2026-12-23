#import <Foundation/Foundation.h>

// NSURLRequestAttribution: the default, set and get, copy and mutableCopy, the
// value's part in equality, and that it is deliberately not archived.

static int failures = 0;

static void expect(BOOL condition, NSString *message)
{
    if (!condition)
    {
        NSLog(@"FAIL: %@", message);
        failures++;
    }
}

static NSMutableURLRequest *makeRequest(NSURLRequestAttribution attribution)
{
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"http://example.test/a?b=c"]
                                                      cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                  timeoutInterval:12.5];
    [r setMainDocumentURL:[NSURL URLWithString:@"http://main.example.test/"]];
    [r setValue:@"1" forHTTPHeaderField:@"X-Probe"];
    [r setAttribution:attribution];
    return r;
}

static void checkOtherFields(NSURLRequest *r, NSString *label)
{
    expect([[r URL] isEqual:[NSURL URLWithString:@"http://example.test/a?b=c"]], [label stringByAppendingString:@": URL"]);
    expect([[r mainDocumentURL] isEqual:[NSURL URLWithString:@"http://main.example.test/"]], [label stringByAppendingString:@": mainDocumentURL"]);
    expect([r cachePolicy] == NSURLRequestReloadIgnoringLocalCacheData, [label stringByAppendingString:@": cachePolicy"]);
    expect([r timeoutInterval] == 12.5, [label stringByAppendingString:@": timeoutInterval"]);
    expect([[r valueForHTTPHeaderField:@"X-Probe"] isEqualToString:@"1"], [label stringByAppendingString:@": X-Probe header"]);
}

int main(void)
{
    @autoreleasepool
    {
        NSMutableURLRequest *fresh = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"http://example.test/"]];
        expect([fresh attribution] == NSURLRequestAttributionDeveloper, @"a new request is developer-attributed");

        NSMutableURLRequest *user = makeRequest(NSURLRequestAttributionUser);
        expect([user attribution] == NSURLRequestAttributionUser, @"set and get");
        checkOtherFields(user, @"after setting the attribution");

        NSURLRequest *copy = [user copy];
        expect([copy attribution] == NSURLRequestAttributionUser, @"copy keeps it");
        expect(![copy isKindOfClass:[NSMutableURLRequest class]], @"copy is immutable");
        checkOtherFields(copy, @"copy");

        NSMutableURLRequest *mutableCopy = [user mutableCopy];
        expect([mutableCopy attribution] == NSURLRequestAttributionUser, @"mutableCopy keeps it");
        checkOtherFields(mutableCopy, @"mutableCopy");

        // The value is part of the request: two requests that differ only in it are not equal.
        expect(![fresh isEqual:user], @"a request that differs only in the attribution is not equal");

        // Deliberately not archived; the archive keeps every other field.
        NSData *data = [NSKeyedArchiver archivedDataWithRootObject:user requiringSecureCoding:YES error:NULL];
        expect(data != nil, @"archiving");
        NSURLRequest *restored = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSURLRequest class] fromData:data error:NULL];
        expect(restored != nil, @"unarchiving");
        expect([restored attribution] == NSURLRequestAttributionDeveloper, @"the attribution is not archived (on purpose)");
        checkOtherFields(restored, @"restored");
    }

    if (failures == 0)
    {
        printf("PASS nsurlrequest-attribution\n");
        return 0;
    }
    printf("FAILED %d\n", failures);
    return 1;
}
