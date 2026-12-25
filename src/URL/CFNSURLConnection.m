#import <CFNetwork/CFNSURLConnection.h>
#import <Foundation/NSLegacyIvarAccess.h>

@implementation NSURLSessionTaskMetrics

NS_EXTRA_SYNTHESIZE_READONLY_OBJECT(NSURLSessionTaskMetrics, taskInterval, _taskInterval, NSDateInterval *, taskInterval)
NS_EXTRA_SYNTHESIZE_READONLY_ASSIGN(NSURLSessionTaskMetrics, redirectCount, _redirectCount, NSUInteger, redirectCount)

- (id)_initWithTaskInterval:(NSDateInterval *)taskInterval redirectCount:(NSUInteger)redirectCount
{
	self = [super init];
	if (self)
	{
		NS_EXTRA(NSURLSessionTaskMetrics, self)->_taskInterval = [taskInterval copy];
		NS_EXTRA(NSURLSessionTaskMetrics, self)->_redirectCount = redirectCount;
	}
	return self;
}

- (void)dealloc
{
	[NS_EXTRA(NSURLSessionTaskMetrics, self)->_taskInterval release];
	[super dealloc];
}

- (NSArray *)transactionMetrics
{
	return [NSArray array];
}

- (NSString *)description
{
	return [NSString stringWithFormat:@"<%@: %p> (Task Interval) %@ (Redirect Count) %lu", [self class], self, NS_EXTRA(NSURLSessionTaskMetrics, self)->_taskInterval, (unsigned long)NS_EXTRA(NSURLSessionTaskMetrics, self)->_redirectCount];
}

@end
