/*
 * Copyright (C) 2026 Lubos Dolezel
 *
 * NSCachedURLResponse can be subclassed: the initializers, -copy and keyed archiving keep the subclass, and its
 * overridden accessors are used. Expected values are those of macOS 26.7.3.
 *
 * Build: clang -framework Foundation -o nscachedurlresponse-subclass nscachedurlresponse-subclass.m
 */
#import <Foundation/Foundation.h>

static int failures;

#define CHECK(cond) do { if (!(cond)) { printf("FAIL: line %d: %s\n", __LINE__, #cond); failures++; } } while (0)

@interface PlainSubclass : NSCachedURLResponse
@end
@implementation PlainSubclass
@end

@interface OverridingSubclass : NSCachedURLResponse
@end
@implementation OverridingSubclass
- (NSData *)data
{
	return [@"over" dataUsingEncoding: NSUTF8StringEncoding];
}
@end

static void checkSubclass(Class cls, NSString *expected)
{
	NSURL *url = [NSURL URLWithString: @"http://example.invalid/x"];
	NSURLResponse *response = [[[NSHTTPURLResponse alloc] initWithURL: url statusCode: 200 HTTPVersion: @"HTTP/1.1"
		headerFields: nil] autorelease];
	NSData *body = [@"body" dataUsingEncoding: NSUTF8StringEncoding];
	NSData *want = [expected dataUsingEncoding: NSUTF8StringEncoding];

	NSCachedURLResponse *cached = [[[cls alloc] initWithResponse: response data: body userInfo: @{@"a": @"b"}
		storagePolicy: NSURLCacheStorageAllowedInMemoryOnly] autorelease];
	CHECK([cached class] == cls);
	CHECK([[[cached response] URL] isEqual: url]);
	CHECK([[cached data] isEqual: want]);
	CHECK([[[cached userInfo] objectForKey: @"a"] isEqual: @"b"]);
	CHECK([cached storagePolicy] == NSURLCacheStorageAllowedInMemoryOnly);
	CHECK([[[cached copy] autorelease] class] == cls);

	NSCachedURLResponse *shorter = [[[cls alloc] initWithResponse: response data: body] autorelease];
	CHECK([shorter class] == cls && [[shorter data] isEqual: want]);

	NSCachedURLResponse *unarchived = [NSKeyedUnarchiver unarchiveObjectWithData:
		[NSKeyedArchiver archivedDataWithRootObject: cached]];
	CHECK([unarchived class] == cls);
	CHECK([[unarchived data] isEqual: want]);
}

int main(void)
{
	@autoreleasepool
	{
		@try
		{
			checkSubclass([PlainSubclass class], @"body");
			checkSubclass([OverridingSubclass class], @"over");
		}
		@catch (NSException *exception)
		{
			printf("FAIL: %s: %s\n", [[exception name] UTF8String], [[exception reason] UTF8String]);
			failures++;
		}
		if (failures)
			return 1;
		printf("PASS: NSCachedURLResponse can be subclassed\n");
	}
	return 0;
}
