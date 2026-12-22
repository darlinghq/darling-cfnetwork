#import <Foundation/Foundation.h>

// HTTP header field names are case-insensitive and a nil value removes the field (VibeDarling/darling#966).
// The nil cases run last: before the fix they terminate the process.

static int failures = 0;

static void expect(BOOL condition, NSString *message)
{
    if (!condition)
    {
        NSLog(@"FAIL: %@", message);
        failures++;
    }
}

int main(void)
{
    @autoreleasepool
    {
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"http://example.test/"]];

        [r setValue:@"a" forHTTPHeaderField:@"X-A"];
        expect([[r valueForHTTPHeaderField:@"x-a"] isEqualToString:@"a"], @"lookup ignores case");
        [r setValue:@"b" forHTTPHeaderField:@"x-a"];
        expect([[r allHTTPHeaderFields] count] == 1, @"replacing with another case keeps one field");
        expect([[r valueForHTTPHeaderField:@"X-A"] isEqualToString:@"b"], @"replacement is visible under the original case");
        [r addValue:@"c" forHTTPHeaderField:@"X-a"];
        expect([[r allHTTPHeaderFields] count] == 1, @"addValue with another case joins the existing field");
        expect([[r valueForHTTPHeaderField:@"x-A"] isEqualToString:@"b,c"], @"addValue appends with a comma");

        [r setValue:@"keep" forHTTPHeaderField:@"X-Keep"];
        [r setValue:nil forHTTPHeaderField:@"x-a"];
        expect([r valueForHTTPHeaderField:@"X-A"] == nil, @"nil removes the field, matched case-insensitively");
        expect([[r allHTTPHeaderFields] count] == 1, @"nil removal leaves other fields");
        expect([[r valueForHTTPHeaderField:@"X-Keep"] isEqualToString:@"keep"], @"unrelated field survives");

        [r setValue:nil forHTTPHeaderField:@"X-Absent"];
        expect([[r allHTTPHeaderFields] count] == 1, @"nil on an absent field adds nothing");
        expect([[r allHTTPHeaderFields] objectForKey:@"X-Absent"] == nil, @"absent field stays absent");

        [r setValue:@"a=1" forHTTPHeaderField:@"cookie"];
        [r addValue:@"b=2" forHTTPHeaderField:@"Cookie"];
        [r addValue:@"c=3" forHTTPHeaderField:@"cookie"];
        expect([[r valueForHTTPHeaderField:@"Cookie"] isEqualToString:@"a=1; b=2; c=3"], @"addValue joins cookies with a semicolon");

        [r setAllHTTPHeaderFields:@{@"X-D": @"1", @"x-d": @"2", @"X-Keep": @"keep"}];
        [r setValue:@"3" forHTTPHeaderField:@"X-d"];
        expect([[r allHTTPHeaderFields] count] == 2, @"setValue leaves one spelling of the field");
        expect([[r valueForHTTPHeaderField:@"x-d"] isEqualToString:@"3"], @"setValue leaves no old value behind");

        [r setAllHTTPHeaderFields:@{@"X-D": @"1", @"x-d": @"2", @"X-Keep": @"keep"}];
        [r setValue:nil forHTTPHeaderField:@"X-d"];
        expect([r valueForHTTPHeaderField:@"x-d"] == nil, @"nil removes every spelling of the field");
        expect([[r allHTTPHeaderFields] count] == 1, @"removing every spelling leaves other fields");

        [r addValue:nil forHTTPHeaderField:@"x-keep"];
        expect([[r valueForHTTPHeaderField:@"X-Keep"] isEqualToString:@"keep"], @"addValue:nil keeps a present field");
        [r addValue:nil forHTTPHeaderField:@"X-Absent"];
        expect([[r allHTTPHeaderFields] count] == 1, @"addValue:nil on an absent field adds nothing");
    }
    if (failures)
    {
        NSLog(@"FAILED: %d check(s)", failures);
        return 1;
    }
    NSLog(@"PASS: HTTP header fields are case-insensitive and nil removes");
    return 0;
}
