#import <Foundation/Foundation.h>
#include <stdio.h>

// HTTP Basic and Digest challenges of NSURLSession tasks
// (https://developer.apple.com/documentation/foundation/handling-an-authentication-challenge)
// against tests/urlsession-test-server.py on 127.0.0.1.
// usage: nsurlsession-auth PORT OTHERPORT

static int failures = 0;

static void expect(BOOL condition, NSString *message)
{
    printf("%s: %s\n", condition ? "PASS" : "FAIL", message.UTF8String);
    if (!condition)
        failures++;
}

typedef void (^Answer)(NSURLSessionAuthChallengeDisposition, NSURLCredential *);

@interface Delegate : NSObject <NSURLSessionDataDelegate>
{
@public
    void (^_challenge)(NSURLAuthenticationChallenge *, Answer);
    NSInteger _asked;
    NSInteger _status;
    NSMutableData *_body;
    NSError *_error;
    dispatch_semaphore_t _done;
}
@end

@implementation Delegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(Answer)answer
{
    _asked++;
    _challenge(challenge, answer);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data
{
    [_body appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    _status = [(NSHTTPURLResponse *)[task response] statusCode];
    _error = [error retain];
    dispatch_semaphore_signal(_done);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task needNewBodyStream:(void (^)(NSInputStream *))handler
{
    handler([NSInputStream inputStreamWithData:[@"streamed" dataUsingEncoding:NSUTF8StringEncoding]]);
}
@end

static int port, otherPort;

static NSURL *urlFor(int where, NSString *path)
{
    return [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d%@", where, path]];
}

static NSURLCredential *credential(NSString *password)
{
    return [NSURLCredential credentialWithUser:@"user" password:password persistence:NSURLCredentialPersistenceNone];
}

static Delegate *run(NSURLRequest *request, BOOL upload, void (^challenge)(NSURLAuthenticationChallenge *, Answer))
{
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    delegate->_challenge = [challenge copy];
    delegate->_body = [[NSMutableData alloc] init];
    delegate->_done = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration] delegate:delegate delegateQueue:nil];
    NSURLSessionTask *task = upload ? [session uploadTaskWithStreamedRequest:request] : [session dataTaskWithRequest:request];
    [task resume];
    expect(dispatch_semaphore_wait(delegate->_done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) == 0, @"the task ends");
    [session finishTasksAndInvalidate];
    return delegate;
}

static NSString *bodyOf(Delegate *delegate)
{
    return [[[NSString alloc] initWithData:delegate->_body encoding:NSUTF8StringEncoding] autorelease];
}

int main(int argc, char **argv)
{
    if (argc != 3)
        return 2;
    port = atoi(argv[1]);
    otherPort = atoi(argv[2]);
    @autoreleasepool
    {
        for (NSString *scheme in @[ @"basic", @"digest" ])
        {
            NSURLRequest *request = [NSURLRequest requestWithURL:urlFor(port, [NSString stringWithFormat:@"/auth?scheme=%@", scheme])];
            Delegate *result = run(request, NO, ^(NSURLAuthenticationChallenge *challenge, Answer answer) {
                NSURLProtectionSpace *space = challenge.protectionSpace;
                expect([space.realm isEqualToString:@"test"] && [space.host isEqualToString:@"127.0.0.1"] && space.port == port &&
                    [space.protocol isEqualToString:NSURLProtectionSpaceHTTP], @"protection space");
                expect([space.authenticationMethod isEqualToString:[scheme isEqualToString:@"basic"] ? NSURLAuthenticationMethodHTTPBasic : NSURLAuthenticationMethodHTTPDigest], @"method");
                NSString *password = challenge.previousFailureCount == 0 ? @"wrong" : @"secret";
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_global_queue(0, 0), ^{
                    answer(NSURLSessionAuthChallengeUseCredential, credential(password));
                    answer(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
                });
            });
            expect(result->_asked == 2 && result->_status == 200 && result->_error == nil && [bodyOf(result) hasPrefix:@"authenticated"],
                [scheme stringByAppendingString:@": a late answer on another thread, answered twice, after a wrong one"]);

            NSMutableURLRequest *post = [[request mutableCopy] autorelease];
            post.HTTPMethod = @"POST";
            result = run(post, YES, ^(NSURLAuthenticationChallenge *challenge, Answer answer) {
                answer(NSURLSessionAuthChallengeUseCredential, credential(@"secret"));
            });
            expect(result->_status == 200 && [bodyOf(result) isEqualToString:@"authenticated streamed"], [scheme stringByAppendingString:@": a streamed body is sent again"]);
        }

        NSURLRequest *request = [NSURLRequest requestWithURL:urlFor(port, @"/auth")];
        NSURLSessionAuthChallengeDisposition declining[] = { NSURLSessionAuthChallengePerformDefaultHandling, NSURLSessionAuthChallengeRejectProtectionSpace, NSURLSessionAuthChallengeUseCredential };
        for (int i = 0; i < 3; i++)
        {
            NSURLSessionAuthChallengeDisposition disposition = declining[i];
            Delegate *result = run(request, NO, ^(NSURLAuthenticationChallenge *challenge, Answer answer) {
                answer(disposition, nil);
            });
            expect(result->_asked == 1 && result->_status == 401 && result->_error == nil && [bodyOf(result) isEqualToString:@"denied"],
                [NSString stringWithFormat:@"disposition %d without a credential delivers the 401", (int)disposition]);
        }
        Delegate *result = run(request, NO, ^(NSURLAuthenticationChallenge *challenge, Answer answer) {
            answer(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
        });
        expect(result->_error.code == NSURLErrorCancelled, @"cancel");

        NSString *away = [NSString stringWithFormat:@"/auth?to=http://127.0.0.1:%d/echo", otherPort];
        result = run([NSURLRequest requestWithURL:urlFor(port, away)], NO, ^(NSURLAuthenticationChallenge *challenge, Answer answer) {
            answer(NSURLSessionAuthChallengeUseCredential, credential(@"secret"));
        });
        expect(result->_status == 200 && [bodyOf(result) rangeOfString:@"authorization"].location == NSNotFound,
            @"no credentials after a redirect to another port");
    }
    printf(failures == 0 ? "PASS\n" : "%d failures\n", failures);
    return failures != 0;
}
