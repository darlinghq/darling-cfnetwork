// Guest test: the URL session task methods of NSURLCache and NSURLCredentialStorage, -removeCachedResponsesSinceDate:
// and -removeCredential:forProtectionSpace:options:
// (https://developer.apple.com/documentation/foundation/urlcache,
// https://developer.apple.com/documentation/foundation/urlcredentialstorage). No ARC.
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

// Declared here as well, so the test also builds against Foundation headers that do not have them yet.
@interface NSURLCache (TaskMethodsUnderTest)
- (void)storeCachedResponse:(NSCachedURLResponse *)cachedResponse forDataTask:(NSURLSessionDataTask *)dataTask;
- (void)getCachedResponseForDataTask:(NSURLSessionDataTask *)dataTask completionHandler:(void (^)(NSCachedURLResponse *))completionHandler;
- (void)removeCachedResponseForDataTask:(NSURLSessionDataTask *)dataTask;
- (void)removeCachedResponsesSinceDate:(NSDate *)date;
@end

@interface NSURLCredentialStorage (TaskMethodsUnderTest)
- (void)getCredentialsForProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task completionHandler:(void (^)(NSDictionary *))completionHandler;
- (void)getDefaultCredentialForProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task completionHandler:(void (^)(NSURLCredential *))completionHandler;
- (void)setCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task;
- (void)setDefaultCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task;
- (void)removeCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space options:(NSDictionary *)options;
- (void)removeCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space options:(NSDictionary *)options task:(NSURLSessionTask *)task;
@end

static int failures;
static void expect(BOOL condition, const char *label)
{
    printf("%s: %s\n", condition ? "PASS" : "FAIL", label);
    failures += !condition;
}

// Overrides only the methods without a task.
@interface OldStyleCache : NSURLCache
{
    int _calls;
}
- (int)calls;
@end
@implementation OldStyleCache
- (int)calls { return _calls; }
- (NSCachedURLResponse *)cachedResponseForRequest:(NSURLRequest *)request
{
    _calls++;
    return [super cachedResponseForRequest:request];
}
- (void)storeCachedResponse:(NSCachedURLResponse *)response forRequest:(NSURLRequest *)request
{
    _calls++;
    [super storeCachedResponse:response forRequest:request];
}
- (void)removeCachedResponseForRequest:(NSURLRequest *)request
{
    _calls++;
    [super removeCachedResponseForRequest:request];
}
@end

@interface OldStyleStorage : NSURLCredentialStorage
{
    int _calls;
}
- (int)calls;
@end
@implementation OldStyleStorage
- (int)calls { return _calls; }
- (NSDictionary *)credentialsForProtectionSpace:(NSURLProtectionSpace *)space
{
    _calls++;
    return [super credentialsForProtectionSpace:space];
}
- (NSURLCredential *)defaultCredentialForProtectionSpace:(NSURLProtectionSpace *)space
{
    _calls++;
    return [super defaultCredentialForProtectionSpace:space];
}
- (void)setCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space
{
    _calls++;
    [super setCredential:credential forProtectionSpace:space];
}
- (void)setDefaultCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space
{
    _calls++;
    [super setDefaultCredential:credential forProtectionSpace:space];
}
- (void)removeCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space
{
    _calls++;
    [super removeCredential:credential forProtectionSpace:space];
}
@end

// Stands in for a task with chosen requests.
@interface FakeTask : NSObject
{
@public
    NSURLRequest *current;
    NSURLRequest *original;
}
@end
@implementation FakeTask
- (NSURLRequest *)currentRequest { return current; }
- (NSURLRequest *)originalRequest { return original; }
@end

static NSURLRequest *requestFor(NSString *path)
{
    return [NSURLRequest requestWithURL:[NSURL URLWithString:[@"http://example.test/" stringByAppendingString:path]]];
}

static NSCachedURLResponse *responseFor(NSURLRequest *request)
{
    NSData *body = [[[request URL] path] dataUsingEncoding:NSUTF8StringEncoding];
    NSURLResponse *response = [[[NSURLResponse alloc] initWithURL:[request URL] MIMEType:@"text/plain"
        expectedContentLength:[body length] textEncodingName:@"utf-8"] autorelease];
    return [[[NSCachedURLResponse alloc] initWithResponse:response data:body] autorelease];
}

static NSURLCache *cacheIn(Class cls, NSURL *directory)
{
    return [[[cls alloc] initWithMemoryCapacity:1 << 20 diskCapacity:4 << 20 directoryURL:directory] autorelease];
}

static void testCacheTaskMethods(NSURL *directory)
{
    OldStyleCache *cache = (OldStyleCache *)cacheIn([OldStyleCache class], directory);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    NSURLRequest *request = requestFor(@"task");
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request];

    [cache storeCachedResponse:responseFor(request) forDataTask:task];
    expect([cache cachedResponseForRequest:request] != nil, "stored under the task's request");
    __block BOOL called = NO;
    __block BOOL found = NO;
    [cache getCachedResponseForDataTask:task completionHandler:^(NSCachedURLResponse *cached) {
        called = YES;
        found = cached != nil;
    }];
    expect(called && found, "the handler gets the response");
    [cache getCachedResponseForDataTask:task completionHandler:nil];
    [cache removeCachedResponseForDataTask:task];
    expect([cache cachedResponseForRequest:request] == nil, "removed through the task");
    // store, lookup, get, remove, lookup
    expect([cache calls] == 5, "a subclass of the request methods sees the task calls");

    FakeTask *fake = [[[FakeTask alloc] init] autorelease];
    fake->original = requestFor(@"original");
    [cache storeCachedResponse:responseFor(fake->original) forDataTask:(NSURLSessionDataTask *)fake];
    expect([cache cachedResponseForRequest:fake->original] != nil, "the original request is used without a current one");

    fake->current = requestFor(@"current");
    [cache storeCachedResponse:responseFor(fake->current) forDataTask:(NSURLSessionDataTask *)fake];
    expect([cache cachedResponseForRequest:fake->current] != nil, "the current request is used when the two differ");

    fake->current = nil;
    fake->original = nil;
    [cache storeCachedResponse:responseFor(request) forDataTask:(NSURLSessionDataTask *)fake];
    [cache removeCachedResponseForDataTask:(NSURLSessionDataTask *)fake];
    __block BOOL empty = NO;
    [cache getCachedResponseForDataTask:(NSURLSessionDataTask *)fake completionHandler:^(NSCachedURLResponse *cached) {
        empty = cached == nil;
    }];
    expect(empty, "a task without a request gets nil");
    [session invalidateAndCancel];
}

static void testRemoveSinceDate(NSURL *directory)
{
    NSURLRequest *older = requestFor(@"older");
    NSURLRequest *newer = requestFor(@"newer");
    NSURLCache *cache = cacheIn([NSURLCache class], directory);
    [cache storeCachedResponse:responseFor(older) forRequest:older];
    usleep(100000);
    NSDate *between = [NSDate date];
    usleep(100000);
    [cache storeCachedResponse:responseFor(newer) forRequest:newer];

    [cache removeCachedResponsesSinceDate:[NSDate distantFuture]];
    expect([cache cachedResponseForRequest:newer] != nil, "nothing is later than the distant future");

    // A second cache on the same directory reads the entries, with their store times, from disk.
    NSURLCache *reloaded = cacheIn([NSURLCache class], directory);
    expect([reloaded cachedResponseForRequest:newer] != nil, "reloaded from disk");
    NSUInteger diskBefore = [reloaded currentDiskUsage];
    [reloaded removeCachedResponsesSinceDate:between];
    expect([reloaded currentDiskUsage] < diskBefore, "the disk usage drops");
    expect([reloaded cachedResponseForRequest:newer] == nil, "a later response is removed");
    expect([reloaded cachedResponseForRequest:older] != nil, "an earlier response is kept");
    NSURLCache *again = cacheIn([NSURLCache class], directory);
    expect([again cachedResponseForRequest:newer] == nil, "and is removed from disk");
    expect([again cachedResponseForRequest:older] != nil, "the earlier one stays on disk");

    NSURLCache *memory = cacheIn([NSURLCache class], directory);
    NSURLRequest *volatileRequest = requestFor(@"memory-only");
    NSCachedURLResponse *memoryOnly = [[[NSCachedURLResponse alloc] initWithResponse:[responseFor(volatileRequest) response]
        data:[NSData dataWithBytes:"m" length:1] userInfo:nil storagePolicy:NSURLCacheStorageAllowedInMemoryOnly] autorelease];
    [memory storeCachedResponse:memoryOnly forRequest:volatileRequest];
    NSUInteger memoryBefore = [memory currentMemoryUsage];
    [memory removeCachedResponsesSinceDate:between];
    expect([memory currentMemoryUsage] < memoryBefore, "the memory usage drops");
    expect([memory cachedResponseForRequest:volatileRequest] == nil, "a memory-only response is removed");
    expect([memory cachedResponseForRequest:older] != nil, "the earlier response is still kept");
}

static void testCredentialTaskMethods(void)
{
    OldStyleStorage *storage = [[[OldStyleStorage alloc] init] autorelease];
    NSURLProtectionSpace *space = [[[NSURLProtectionSpace alloc] initWithHost:@"example.test" port:443
        protocol:NSURLProtectionSpaceHTTPS realm:@"realm" authenticationMethod:NSURLAuthenticationMethodHTTPBasic] autorelease];
    NSURLCredential *alice = [NSURLCredential credentialWithUser:@"alice" password:@"1" persistence:NSURLCredentialPersistenceForSession];
    NSURLCredential *bob = [NSURLCredential credentialWithUser:@"bob" password:@"2" persistence:NSURLCredentialPersistenceForSession];
    NSURLSessionTask *task = (NSURLSessionTask *)[[[FakeTask alloc] init] autorelease];

    [storage setCredential:alice forProtectionSpace:space task:task];
    [storage setDefaultCredential:bob forProtectionSpace:space task:task];
    __block NSUInteger count = 0;
    __block NSURLCredential *chosen = nil;
    [storage getCredentialsForProtectionSpace:space task:task completionHandler:^(NSDictionary *credentials) {
        count = [credentials count];
    }];
    [storage getDefaultCredentialForProtectionSpace:space task:task completionHandler:^(NSURLCredential *credential) {
        chosen = credential;
    }];
    expect(count == 2, "the handler gets the credentials");
    expect([chosen isEqual:bob], "the handler gets the default credential");
    [storage getCredentialsForProtectionSpace:space task:task completionHandler:nil];
    [storage getDefaultCredentialForProtectionSpace:space task:task completionHandler:nil];

    [storage removeCredential:alice forProtectionSpace:space options:nil];
    [storage removeCredential:bob forProtectionSpace:space options:[NSDictionary dictionary] task:task];
    expect([[storage allCredentials] count] == 0, "both removal forms remove a session credential");
    // set, set default, get, get default, remove, remove
    expect([storage calls] == 6, "a subclass of the older methods sees the new calls");

    NSURLCredential *synced = [NSURLCredential credentialWithUser:@"carol" password:@"3" persistence:NSURLCredentialPersistenceSynchronizable];
    [storage setCredential:synced forProtectionSpace:space];
    [storage removeCredential:synced forProtectionSpace:space options:nil];
    [storage removeCredential:synced forProtectionSpace:space options:nil task:task];
    expect([[[storage allCredentials] objectForKey:space] objectForKey:@"carol"] != nil,
           "without the option a synchronizable credential is kept");
    [storage removeCredential:synced forProtectionSpace:space];
    expect([[storage allCredentials] count] == 0, "the form without options removes it");

    __block BOOL none = NO;
    [storage getCredentialsForProtectionSpace:space task:task completionHandler:^(NSDictionary *credentials) {
        none = credentials == nil;
    }];
    expect(none, "nil when the space has no credentials");
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    char first[] = "/tmp/nsurl-task-storage.XXXXXX";
    char second[] = "/tmp/nsurl-task-storage.XXXXXX";
    if (mkdtemp(first) == NULL || mkdtemp(second) == NULL) {
        puts("FAIL: mkdtemp");
        return 1;
    }

    testCacheTaskMethods([NSURL fileURLWithPath:[NSString stringWithUTF8String:first] isDirectory:YES]);
    testRemoveSinceDate([NSURL fileURLWithPath:[NSString stringWithUTF8String:second] isDirectory:YES]);
    testCredentialTaskMethods();

    [[NSFileManager defaultManager] removeItemAtPath:[NSString stringWithUTF8String:first] error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:[NSString stringWithUTF8String:second] error:NULL];
    [pool drain];
    return failures ? 1 : 0;
}
