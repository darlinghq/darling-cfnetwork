#import <Foundation/Foundation.h>

// NSURLSession request bodies read from a stream, against
// tests/urlsession-test-server.py.
// usage: nsurlsession-body-stream HTTP_BASE   e.g. http://127.0.0.1:8766

static int failures = 0;
static NSString *base;

static void expect(BOOL condition, NSString *message)
{
    if (!condition)
    {
        NSLog(@"FAIL: %@", message);
        failures++;
    }
}

static NSInputStream *stream(NSString *text)
{
    return [NSInputStream inputStreamWithData:[text dataUsingEncoding:NSUTF8StringEncoding]];
}

static NSMutableURLRequest *post(NSString *path)
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[base stringByAppendingString:path]]];
    [request setHTTPMethod:@"POST"];
    [request setTimeoutInterval:10];
    return request;
}

@interface PlainStream : NSInputStream
{
    int asked;
    BOOL sent;
}
@end

@implementation PlainStream
- (void)open {}
- (void)close {}
- (NSStreamStatus)streamStatus { return sent ? NSStreamStatusAtEnd : NSStreamStatusOpen; }
- (NSError *)streamError { return nil; }
- (BOOL)hasBytesAvailable { return ++asked > 3; }
- (NSInteger)read:(uint8_t *)buffer maxLength:(NSUInteger)length
{
    if (sent || length < 5)
        return 0;
    memcpy(buffer, "plain", 5);
    sent = YES;
    return 5;
}
@end

// One task's delegate: gives out `bodies` streams, then none.
@interface Upload : NSObject <NSURLSessionDataDelegate>
{
@public
    int bodies, asked;
    BOOL answersTwice;
    int64_t totalSent, expectedToSend;
    NSMutableData *received;
    NSError *error;
    dispatch_semaphore_t done;
}
@end

@implementation Upload
- (id)init
{
    self = [super init];
    received = [[NSMutableData alloc] init];
    done = dispatch_semaphore_create(0);
    return self;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task needNewBodyStream:(void (^)(NSInputStream *))completionHandler
{
    completionHandler(++asked <= bodies ? stream(@"from the delegate") : nil);
    if (answersTwice)
        completionHandler(stream(@"from the delegate"));
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didSendBodyData:(int64_t)sent totalBytesSent:(int64_t)total totalBytesExpectedToSend:(int64_t)expected
{
    totalSent = total;
    expectedToSend = expected;
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data
{
    [received appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)failure
{
    error = [failure retain];
    dispatch_semaphore_signal(done);
}
@end

// Follows a redirect, then calls the handler again to decline it.
@interface FollowThenDecline : Upload
@end

@implementation FollowThenDecline
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler
{
    completionHandler(request);
    completionHandler(nil);
}
@end

static NSDictionary *finish(Upload *upload, NSString *name)
{
    expect(dispatch_semaphore_wait(upload->done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) == 0,
        [name stringByAppendingString:@" did not finish"]);
    return [upload->received length] ? [NSJSONSerialization JSONObjectWithData:upload->received options:0 error:NULL] : nil;
}

static Upload *start(NSURLRequest *request, BOOL streamedTask, int bodies)
{
    Upload *upload = [[Upload alloc] init];
    upload->bodies = bodies;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                          delegate:upload delegateQueue:nil];
    NSURLSessionTask *task = streamedTask ? [session uploadTaskWithStreamedRequest:request] : [session dataTaskWithRequest:request];
    [task resume];
    [session finishTasksAndInvalidate];
    return upload;
}

int main(int argc, char **argv)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    base = [NSString stringWithUTF8String:argv[1]];

    NSMutableURLRequest *request = post(@"/echo");
    [request setHTTPBodyStream:stream(@"streamed body")];
    Upload *upload = start(request, NO, 0);
    NSDictionary *echo = finish(upload, @"chunked");
    expect([echo[@"body"] isEqual:@"streamed body"], @"chunked body");
    expect([echo[@"headers"][@"transfer-encoding"] isEqual:@"chunked"], @"chunked header");
    expect(upload->expectedToSend == NSURLSessionTransferSizeUnknown, @"chunked size is unknown");
    expect(upload->totalSent == 13, @"framing is not counted");

    request = post(@"/echo");
    [request setHTTPMethod:@"PUT"];
    [request setHTTPBodyStream:stream(@"streamed body")];
    [request setValue:@"13" forHTTPHeaderField:@"Content-Length"];
    upload = start(request, NO, 0);
    echo = finish(upload, @"known length");
    expect([echo[@"method"] isEqual:@"PUT"] && [echo[@"body"] isEqual:@"streamed body"], @"known length body");
    expect([echo[@"headers"][@"content-length"] isEqual:@"13"] && !echo[@"headers"][@"transfer-encoding"], @"known length headers");
    expect(upload->expectedToSend == 13, @"known size");

    [request setHTTPBodyStream:stream(@"short")];
    upload = start(request, NO, 0);
    finish(upload, @"short stream");
    // Without stream support every such request fails with NSURLErrorUnknown, so
    // the reason is checked too.
    expect([upload->error code] == NSURLErrorUnknown && [[upload->error localizedDescription] rangeOfString:@"Content-Length"].length != 0,
        @"a stream shorter than its length fails");

    request = post(@"/echo");
    [request setHTTPBodyStream:stream(@"")];
    [request setTimeoutInterval:3];
    upload = start(request, NO, 0);
    echo = finish(upload, @"empty stream");
    expect(upload->error == nil && [echo[@"body"] isEqual:@""], @"an empty stream is an empty body");

    request = post(@"/redirect?status=307&to=%2Fredirect%3Fstatus%3D307%26to%3D%2Fecho");
    [request setHTTPBodyStream:stream(@"from the request")];
    upload = start(request, NO, 2);
    echo = finish(upload, @"two redirects");
    expect(upload->asked == 2 && [echo[@"body"] isEqual:@"from the delegate"], @"each redirect asks for a new stream");

    CFReadStreamRef stalled;
    CFWriteStreamRef writer;
    CFStreamCreateBoundPair(NULL, &stalled, &writer, 4096);
    CFWriteStreamOpen(writer);
    request = post(@"/reject");
    [request setHTTPBodyStream:(NSInputStream *)stalled];
    upload = start(request, NO, 0);
    finish(upload, @"rejected while stalled");
    expect(upload->error == nil, @"an error status ends a stalled upload");
    CFWriteStreamClose(writer);

    upload = [[Upload alloc] init];
    upload->answersTwice = YES;
    upload->bodies = 1;
    NSURLSession *twice = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                        delegate:upload delegateQueue:nil];
    [[twice uploadTaskWithStreamedRequest:post(@"/echo")] resume];
    echo = finish(upload, @"handler called twice");
    expect([echo[@"body"] isEqual:@"from the delegate"], @"one transfer");

    upload = start(post(@"/echo"), YES, 1);
    echo = finish(upload, @"streamed upload task");
    expect(upload->asked == 1 && [echo[@"body"] isEqual:@"from the delegate"], @"the delegate gives the body");

    upload = start(post(@"/redirect?status=307&to=/echo"), YES, 2);
    echo = finish(upload, @"307");
    expect(upload->asked == 2 && [echo[@"body"] isEqual:@"from the delegate"], @"307 asks for a new stream");

    upload = start(post(@"/redirect?status=307&to=/echo"), YES, 1);
    finish(upload, @"307 without a stream");
    expect([upload->error code] == NSURLErrorRequestBodyStreamExhausted, @"no new stream is an error");

    upload = start(post(@"/redirect?status=303&to=/echo"), YES, 1);
    echo = finish(upload, @"303");
    expect(upload->asked == 1 && [echo[@"method"] isEqual:@"GET"] && [echo[@"body"] isEqual:@""], @"303 drops the body");

    // A producer slower than the transfer.
    CFReadStreamRef input;
    CFWriteStreamRef output;
    CFStreamCreateBoundPair(NULL, &input, &output, 4096);
    CFWriteStreamOpen(output);
    request = post(@"/echo");
    [request setHTTPBodyStream:(NSInputStream *)input];
    upload = start(request, NO, 0);
    for (int i = 0; i < 3; i++)
    {
        [NSThread sleepForTimeInterval:0.3];
        CFWriteStreamWrite(output, (const UInt8 *)"piece ", 6);
    }
    CFWriteStreamClose(output);
    echo = finish(upload, @"slow producer");
    expect([echo[@"body"] isEqual:@"piece piece piece "], @"slow producer body");

    // A producer that never writes: cancel, and the idle timeout.
    for (int cancel = 0; cancel < 2; cancel++)
    {
        CFStreamCreateBoundPair(NULL, &input, &output, 4096);
        CFWriteStreamOpen(output);
        request = post(@"/echo");
        [request setHTTPBodyStream:(NSInputStream *)input];
        [request setTimeoutInterval:2];
        upload = [[Upload alloc] init];
        NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                              delegate:upload delegateQueue:nil];
        NSURLSessionTask *task = [session dataTaskWithRequest:request];
        [task resume];
        if (cancel)
        {
            [NSThread sleepForTimeInterval:0.3];
            [task cancel];
        }
        finish(upload, @"stalled");
        expect([upload->error code] == (cancel ? NSURLErrorCancelled : NSURLErrorTimedOut), @"stalled producer");
        CFWriteStreamClose(output);
    }

    // Upload tasks send their own data or file, not the request's body.
    NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"nsurlsession-upload-body"]];
    NSData *content = [@"from the argument" dataUsingEncoding:NSUTF8StringEncoding];
    [content writeToURL:file atomically:YES];
    request = post(@"/redirect?status=307&to=/echo");
    [request setHTTPBodyStream:stream(@"from the request")];
    for (int fromFile = 0; fromFile < 2; fromFile++)
    {
        upload = [[Upload alloc] init];
        NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                              delegate:upload delegateQueue:nil];
        [(fromFile ? [session uploadTaskWithRequest:request fromFile:file] : [session uploadTaskWithRequest:request fromData:content]) resume];
        echo = finish(upload, @"upload task");
        expect([echo[@"body"] isEqual:@"from the argument"], fromFile ? @"upload from a file" : @"upload from data");
    }
    [[NSFileManager defaultManager] removeItemAtURL:file error:NULL];

    upload = [[Upload alloc] init];
    NSURLSession *missing = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                          delegate:upload delegateQueue:nil];
    [[missing uploadTaskWithRequest:post(@"/echo") fromFile:file] resume];
    finish(upload, @"missing file");
    expect([upload->error code] == NSURLErrorCannotOpenFile, @"a missing file fails the task");

    // A subclass with only what reading needs: it stalls once, and has no
    // delegate or run loop methods.
    request = post(@"/echo");
    [request setHTTPBodyStream:[[[PlainStream alloc] init] autorelease]];
    upload = start(request, NO, 0);
    echo = finish(upload, @"plain subclass");
    expect([echo[@"body"] isEqual:@"plain"], @"a subclass without scheduling still uploads");

    upload = [[FollowThenDecline alloc] init];
    NSURLSession *redirecting = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                              delegate:upload delegateQueue:nil];
    [[redirecting dataTaskWithRequest:post(@"/redirect?status=307&to=/echo")] resume];
    echo = finish(upload, @"redirect handler called twice");
    expect([echo[@"method"] isEqual:@"POST"], @"the second call does nothing");

    printf(failures == 0 ? "PASS\n" : "%d failures\n", failures);
    [pool drain];
    return failures != 0;
}
