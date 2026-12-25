#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// Copyright (C) 2026 Lubos Dolezel
//
// quirk: the Apple ID context of NSURLSession (NSURLSessionConfiguration's
// _appleIDContext, SPI), an object that adds header fields to the requests of
// a session's tasks and decides about responses whose status it lists. Every
// check is behaviour observed on macOS 27.3 (arm64) with this test's own
// context object and server:
// - the property is nil by default; setting it, copying the configuration,
//   creating a session and creating a task copy the context;
// - a session asks it once for relevantHTTPStatusCodes, when it is created;
//   nil means that the context takes no part;
// - before each request it is asked with a nil response, off the main thread
//   and the delegate queue: NO cancels the task, YES sends the request with
//   its fields in place of the request's; a request it gives is ignored;
// - it is asked about a response with a listed status before the caller hears
//   of it, before a redirect is followed, a challenge offered or a cookie
//   stored. NO delivers the response; YES sends the request again with the
//   given fields, or without fields after asking anew, or sends the given
//   request after asking anew;
// - http and https only; the task's timeouts cover the wait for its answer.
// The server is in this process, on 127.0.0.1. usage: nsurlsession-apple-id-context

@interface NSURLSessionConfiguration (AppleIDContext)
@property (copy) id _appleIDContext;
@end

@interface NSURLSessionTask (Configuration)
- (void)_adoptEffectiveConfiguration:(NSURLSessionConfiguration *)configuration;
@end

@interface NSHTTPCookieStorage (PrivateSPI)
- (id)_initWithIdentifier:(NSString *)identifier private:(bool)isPrivate;
@end

static int failures = 0;

static void expect(BOOL condition, NSString *message)
{
    printf("%s: %s\n", condition ? "PASS" : "FAIL", message.UTF8String);
    fflush(stdout);
    if (!condition)
        failures++;
}

static void expectEqual(id got, id expected, NSString *what)
{
    BOOL ok = got == expected || [got isEqual:expected];
    expect(ok, ok ? what : [NSString stringWithFormat:@"%@ (got %@, expected %@)", what, got, expected]);
}

#pragma mark - Server

// Paths: /s/CODE answers CODE, /once/CODE does so for the first request and
// answers 200 to later ones, /to/CODE/PORT/PATH redirects to PATH on PORT,
// /cookie/... is /... with a Set-Cookie field, /auth wants an Authorization
// field. The body of a response is "body CODE".
static int ports[2];
static NSMutableArray *requests; // dictionaries: line, headers (lowercase names), body
static NSCountedSet *counts;

static void *serveConnection(void *argument)
{
    int fd = (int)(intptr_t)argument;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSMutableData *input = [NSMutableData data];
    char c;
    while (!([input length] >= 4 && memcmp((const char *)[input bytes] + [input length] - 4, "\r\n\r\n", 4) == 0) && read(fd, &c, 1) == 1)
        [input appendBytes:&c length:1];
    NSString *head = [[[NSString alloc] initWithData:input encoding:NSISOLatin1StringEncoding] autorelease];
    NSArray *lines = [head componentsSeparatedByString:@"\r\n"];
    NSArray *first = [[lines objectAtIndex:0] componentsSeparatedByString:@" "];
    if ([first count] == 3)
    {
        NSMutableDictionary *headers = [NSMutableDictionary dictionary];
        for (NSString *line in lines)
        {
            NSRange colon = [line rangeOfString:@":"];
            if (line != [lines objectAtIndex:0] && colon.location != NSNotFound)
                [headers setObject:[[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                            forKey:[[line substringToIndex:colon.location] lowercaseString]];
        }
        NSMutableData *body = [NSMutableData data];
        if ([headers objectForKey:@"transfer-encoding"] != nil)
        {
            for (;;)
            {
                char size[32];
                size_t n = 0;
                while (n < sizeof(size) - 1 && read(fd, &c, 1) == 1 && c != '\n')
                    size[n++] = c;
                size[n] = '\0';
                long left = strtol(size, NULL, 16);
                BOOL last = left <= 0;
                for (long i = 0; i < left + 2 && read(fd, &c, 1) == 1; i++)
                {
                    if (i < left)
                        [body appendBytes:&c length:1];
                }
                if (last)
                    break;
            }
        }
        else
        {
            for (int left = [[headers objectForKey:@"content-length"] intValue]; left > 0 && read(fd, &c, 1) == 1; left--)
                [body appendBytes:&c length:1];
        }

        NSString *target = [first objectAtIndex:1];
        NSUInteger count;
        @synchronized(requests)
        {
            [counts addObject:target];
            count = [counts countForObject:target];
            [requests addObject:@{ @"line": [NSString stringWithFormat:@"%@ %@", [first objectAtIndex:0], target], @"headers": headers,
                @"body": [[[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding] autorelease] }];
        }

        int code = 200;
        NSString *fields = @"";
        if ([target hasPrefix:@"/cookie/"])
        {
            fields = @"Set-Cookie: c=1; Path=/\r\n";
            target = [target substringFromIndex:7];
        }
        NSArray *parts = [target componentsSeparatedByString:@"/"];
        NSString *kind = [parts objectAtIndex:1];
        if ([kind isEqualToString:@"s"] || ([kind isEqualToString:@"once"] && count == 1))
        {
            code = [[parts objectAtIndex:2] intValue];
        }
        else if ([kind isEqualToString:@"to"])
        {
            code = [[parts objectAtIndex:2] intValue];
            fields = [fields stringByAppendingFormat:@"Location: http://127.0.0.1:%@/%@\r\n", [parts objectAtIndex:3],
                [[parts subarrayWithRange:NSMakeRange(4, [parts count] - 4)] componentsJoinedByString:@"/"]];
        }
        else if ([kind isEqualToString:@"auth"] && [headers objectForKey:@"authorization"] == nil)
        {
            code = 401;
            fields = [fields stringByAppendingString:@"WWW-Authenticate: Basic realm=\"test\"\r\n"];
        }
        NSString *response = [NSString stringWithFormat:@"HTTP/1.1 %d Status\r\n%@Content-Length: 8\r\nConnection: close\r\n\r\nbody %d", code, fields, code];
        write(fd, [response UTF8String], strlen([response UTF8String]));
    }
    close(fd);
    [pool drain];
    return NULL;
}

static void *serve(void *argument)
{
    int listener = (int)(intptr_t)argument;
    for (;;)
    {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0)
            return NULL;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        pthread_t thread;
        pthread_create(&thread, NULL, serveConnection, (void *)(intptr_t)fd);
        pthread_detach(thread);
    }
}

static void startServer(int index)
{
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t length = sizeof(address);
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (bind(listener, (struct sockaddr *)&address, length) != 0 || listen(listener, 16) != 0 ||
        getsockname(listener, (struct sockaddr *)&address, &length) != 0)
    {
        perror("server");
        exit(2);
    }
    ports[index] = ntohs(address.sin_port);
    pthread_t thread;
    pthread_create(&thread, NULL, serve, (void *)(intptr_t)listener);
    pthread_detach(thread);
}

#pragma mark - Context

typedef void (^Reply)(BOOL proceed, NSDictionary *headers, NSURLRequest *request);
typedef void (^Script)(NSHTTPURLResponse *response, int question, Reply reply);

// What a context and its copies share.
@interface Record : NSObject
{
@public
    Script script;
    id codes;
    int copies, codesAsked, questions;
    BOOL onMainThread, onDelegateQueue;
    NSMutableArray *asked; // "-" or the status of the response
    NSURLSession *session;
    NSURLSessionTask *task;
}
@end

@implementation Record
@end

@interface Context : NSObject <NSCopying>
{
@public
    Record *record;
}
@end

@implementation Context
- (id)initWithRecord:(Record *)value
{
    self = [super init];
    record = [value retain];
    return self;
}
- (void)dealloc
{
    [record release];
    [super dealloc];
}
- (id)copyWithZone:(NSZone *)zone
{
    __sync_fetch_and_add(&record->copies, 1);
    return [[[self class] allocWithZone:zone] initWithRecord:record];
}
- (id)relevantHTTPStatusCodes
{
    record->codesAsked++;
    return record->codes;
}
- (void)askWithSession:(NSURLSession *)session task:(NSURLSessionTask *)task response:(NSHTTPURLResponse *)response reply:(Reply)reply
{
    int question;
    @synchronized(record)
    {
        question = ++record->questions;
        [record->asked addObject:response != nil ? [NSString stringWithFormat:@"%ld", (long)[response statusCode]] : @"-"];
        record->session = session;
        record->task = task;
        if ([NSThread isMainThread])
            record->onMainThread = YES;
        if ([NSOperationQueue currentQueue] == [session delegateQueue])
            record->onDelegateQueue = YES;
    }
    record->script(response, question, reply);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task getAppleIDHeadersForResponse:(NSHTTPURLResponse *)response completionHandler:(void (^)(BOOL, NSDictionary *))completionHandler
{
    [self askWithSession:session task:task response:response reply:^(BOOL proceed, NSDictionary *headers, NSURLRequest *request) {
        completionHandler(proceed, headers);
    }];
}
@end

@interface RequestContext : Context
@end

@implementation RequestContext
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task getAppleIDRequestOrHeadersForResponse:(NSHTTPURLResponse *)response completionHandler:(Reply)completionHandler
{
    [self askWithSession:session task:task response:response reply:completionHandler];
}
@end

static Record *record(id codes, Script script)
{
    Record *result = [[Record alloc] init];
    result->codes = [codes retain];
    result->script = [script copy];
    result->asked = [[NSMutableArray alloc] init];
    return result;
}

static NSDictionary *numbered(int question)
{
    return @{ @"X-Context": [NSString stringWithFormat:@"%d", question] };
}

#pragma mark - Client

@interface Delegate : NSObject <NSURLSessionDataDelegate>
{
@public
    NSMutableArray *events;
    NSMutableData *body;
    NSError *error;
    int streams;
    dispatch_semaphore_t done;
}
@end

@implementation Delegate
- (id)init
{
    self = [super init];
    events = [[NSMutableArray alloc] init];
    body = [[NSMutableData alloc] init];
    done = dispatch_semaphore_create(0);
    return self;
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler
{
    [events addObject:[NSString stringWithFormat:@"response %ld", (long)[(NSHTTPURLResponse *)response statusCode]]];
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data
{
    [body appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler
{
    [events addObject:@"challenge"];
    completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialWithUser:@"user" password:@"secret" persistence:NSURLCredentialPersistenceNone]);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task needNewBodyStream:(void (^)(NSInputStream *))completionHandler
{
    completionHandler([NSInputStream inputStreamWithData:[[NSString stringWithFormat:@"stream %d", ++streams] dataUsingEncoding:NSUTF8StringEncoding]]);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)failure
{
    error = [failure retain];
    [events addObject:failure != nil ? [NSString stringWithFormat:@"error %ld", (long)[failure code]] : @"end"];
    dispatch_semaphore_signal(done);
}
@end

static NSMutableURLRequest *request(NSString *method, NSString *path)
{
    NSMutableURLRequest *result = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d%@", ports[0], path]]];
    [result setHTTPMethod:method];
    return result;
}

static NSData *bytes(NSString *text)
{
    return [text dataUsingEncoding:NSUTF8StringEncoding];
}

static NSURLSessionConfiguration *configurationWith(Record *shared)
{
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    [configuration setConnectionProxyDictionary:@{}];
    if (shared != nil)
        [configuration set_appleIDContext:[[[RequestContext alloc] initWithRecord:shared] autorelease]];
    return configuration;
}

typedef NSURLSessionTask *(^MakeTask)(NSURLSession *session);

static void forgetRequests(void)
{
    @synchronized(requests)
    {
        [requests removeAllObjects];
        [counts removeAllObjects];
    }
}

static BOOL finish(Delegate *delegate)
{
    return dispatch_semaphore_wait(delegate->done, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) == 0;
}

static Delegate *runTask(NSURLSessionConfiguration *configuration, MakeTask make)
{
    forgetRequests();
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:delegate delegateQueue:nil];
    [make(session) resume];
    if (!finish(delegate))
        expect(NO, @"the task ends");
    [session finishTasksAndInvalidate];
    return delegate;
}

static Delegate *run(Record *shared, NSURLRequest *toSend)
{
    return runTask(configurationWith(shared), ^NSURLSessionTask *(NSURLSession *session) { return [session dataTaskWithRequest:toSend]; });
}

// One field of every request the server got: "-" for a request without it.
static NSString *sentField(NSString *name)
{
    NSMutableArray *values = [NSMutableArray array];
    @synchronized(requests)
    {
        for (NSDictionary *each in requests)
        {
            NSString *value = [[each objectForKey:@"headers"] objectForKey:name];
            [values addObject:value != nil ? value : @"-"];
        }
    }
    return [values componentsJoinedByString:@","];
}

static NSString *sent(NSString *key)
{
    @synchronized(requests)
    {
        return [[requests valueForKey:key] componentsJoinedByString:@","];
    }
}

static NSString *eventsOf(Delegate *delegate)
{
    return [delegate->events componentsJoinedByString:@","];
}

static NSString *askedOf(Record *shared)
{
    @synchronized(shared)
    {
        return [shared->asked componentsJoinedByString:@","];
    }
}

static NSString *bodyOf(Delegate *delegate)
{
    return [[[NSString alloc] initWithData:delegate->body encoding:NSUTF8StringEncoding] autorelease];
}

#pragma mark - Tests

static void testProperty(Script yes)
{
    expect([[NSURLSessionConfiguration defaultSessionConfiguration] _appleIDContext] == nil &&
        [[NSURLSessionConfiguration ephemeralSessionConfiguration] _appleIDContext] == nil, @"no context by default");
    Record *shared = record(@[ @433 ], yes);
    Context *context = [[[RequestContext alloc] initWithRecord:shared] autorelease];
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    [configuration set_appleIDContext:context];
    expect(shared->copies == 1 && [configuration _appleIDContext] != context && ((Context *)[configuration _appleIDContext])->record == shared, @"the setter copies");
    NSURLSessionConfiguration *copy = [[configuration copy] autorelease];
    expect(shared->copies == 2 && ((Context *)[copy _appleIDContext])->record == shared, @"a copied configuration has a copy of the context");
    [configuration set_appleIDContext:nil];
    expect([configuration _appleIDContext] == nil && [copy _appleIDContext] != nil, @"nil clears it");
    expect(shared->codesAsked == 0, @"a configuration does not ask for the status codes");
}

static void testRequestPhase(Script yes)
{
    Delegate *result = run(nil, request(@"GET", @"/once/433"));
    expectEqual(eventsOf(result), @"response 433,end", @"without a context: one request");

    Record *shared = record(@[ @433 ], yes);
    NSMutableURLRequest *toSend = request(@"POST", @"/s/200");
    [toSend setHTTPBody:bytes(@"hello")];
    [toSend setValue:@"request" forHTTPHeaderField:@"X-Context"];
    __block NSURLSessionTask *task = nil;
    NSURLSessionConfiguration *configuration = configurationWith(shared);
    [configuration setHTTPAdditionalHeaders:@{ @"X-Context": @"additional", @"X-Additional": @"kept" }];
    result = runTask(configuration, ^NSURLSessionTask *(NSURLSession *session) { return task = [session dataTaskWithRequest:toSend]; });
    expectEqual(sentField(@"x-context"), @"1", @"the context's field replaces the request's and the configuration's");
    expectEqual(sentField(@"x-additional"), @"kept", @"other fields are kept");
    expectEqual(sent(@"body"), @"hello", @"the body is sent");
    expectEqual([[task currentRequest] valueForHTTPHeaderField:@"X-Context"], @"request", @"currentRequest does not show the context's fields");
    expect(shared->task == task && [shared->session isKindOfClass:[NSURLSession class]], @"the context gets the session and the task");
    expect(!shared->onMainThread && !shared->onDelegateQueue, @"it is asked off the main thread and the delegate queue");
    expect(shared->copies >= 3 && shared->codesAsked == 1, @"it is copied for the task and asked once for the codes");

    shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) {
        reply(YES, @{ @"x-CONTEXT": @"other case", @"X-Empty": @"", @"X-Bad": @"a\r\nX-Injected: 1" }, nil);
    });
    run(shared, toSend);
    expectEqual(sentField(@"x-context"), @"other case", @"field names are compared without regard to case");
    expect([sentField(@"x-empty") isEqualToString:@""] && [sentField(@"x-bad") isEqualToString:@"-"] && [sentField(@"x-injected") isEqualToString:@"-"],
        @"an empty value is sent, a value with a line break is not");

    shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(YES, nil, nil); });
    result = run(shared, toSend);
    expectEqual(sentField(@"x-context"), @"request", @"YES without fields sends the request unchanged");

    shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(NO, numbered(question), nil); });
    result = run(shared, toSend);
    expect([requests count] == 0 && [eventsOf(result) isEqualToString:@"error -999"] && [[result->error domain] isEqualToString:NSURLErrorDomain], @"NO cancels the task and sends nothing");

    shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(YES, numbered(question), request(@"GET", @"/other")); });
    run(shared, toSend);
    expectEqual(sent(@"line"), @"POST /s/200", @"a request given before sending is ignored");

    // Without the method that takes a request, the other one is called.
    shared = record(@[ @433 ], yes);
    configuration = configurationWith(nil);
    [configuration set_appleIDContext:[[[Context alloc] initWithRecord:shared] autorelease]];
    result = runTask(configuration, ^NSURLSessionTask *(NSURLSession *session) { return [session dataTaskWithRequest:request(@"GET", @"/once/433")]; });
    expect([askedOf(shared) isEqualToString:@"-,433"] && [sentField(@"x-context") isEqualToString:@"1,2"], @"a context with the headers method only");
}

static void testStatusCodes(Script yes)
{
    Record *shared = record(nil, yes);
    Delegate *result = run(shared, request(@"GET", @"/s/433"));
    expect(shared->codesAsked == 1 && shared->questions == 0 && [eventsOf(result) isEqualToString:@"response 433,end"], @"nil codes: the context takes no part");

    shared = record(@[], yes);
    result = run(shared, request(@"GET", @"/s/433"));
    expect([askedOf(shared) isEqualToString:@"-"] && [eventsOf(result) isEqualToString:@"response 433,end"], @"no codes: it is asked before the request only");

    shared = record(@[ @500 ], yes);
    result = run(shared, request(@"GET", @"/s/433"));
    expect([askedOf(shared) isEqualToString:@"-"] && [bodyOf(result) isEqualToString:@"body 433"], @"a status that is not listed is delivered");

    shared = record([NSSet setWithObjects:@431, @433, nil], yes);
    result = run(shared, request(@"GET", @"/once/433"));
    expectEqual(eventsOf(result), @"response 200,end", @"the codes may be a set");

    shared = record(@[ @500 ], yes);
    forgetRequests();
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configurationWith(shared) delegate:delegate delegateQueue:nil];
    shared->codes = [@[ @433 ] retain];
    [[session dataTaskWithRequest:request(@"GET", @"/s/433")] resume];
    finish(delegate);
    [[session dataTaskWithRequest:request(@"GET", @"/s/433")] resume];
    finish(delegate);
    [session finishTasksAndInvalidate];
    expect(shared->codesAsked == 1 && [askedOf(shared) isEqualToString:@"-,-"], @"a session with two tasks asks for the codes once, when it is created");
}

static void testResponsePhase(Script yes)
{
    Script no = ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(response == nil, numbered(question), nil); };
    Record *shared = record(@[ @433 ], no);
    Delegate *result = run(shared, request(@"GET", @"/s/433"));
    expect([askedOf(shared) isEqualToString:@"-,433"] && [requests count] == 1, @"NO to a response: no second request");
    expect([eventsOf(result) isEqualToString:@"response 433,end"] && [bodyOf(result) isEqualToString:@"body 433"], @"it is delivered with its body");

    shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) {
        reply(response == nil, nil, nil);
        if (response != nil)
            reply(YES, numbered(question), nil);
    });
    result = run(shared, request(@"GET", @"/s/433"));
    expect([requests count] == 1 && [eventsOf(result) isEqualToString:@"response 433,end"], @"a second answer about a response is ignored");

    shared = record(@[ @433 ], yes);
    NSMutableURLRequest *post = request(@"POST", @"/once/433");
    [post setHTTPBody:bytes(@"hello")];
    result = run(shared, post);
    expect([askedOf(shared) isEqualToString:@"-,433"] && [sentField(@"x-context") isEqualToString:@"1,2"], @"YES with fields: sent again with them, without asking anew");
    expectEqual(sent(@"body"), @"hello,hello", @"the body is sent again");
    expect([eventsOf(result) isEqualToString:@"response 200,end"] && [bodyOf(result) isEqualToString:@"body 200"], @"the first response is not delivered");

    shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(YES, response != nil ? nil : numbered(question), nil); });
    result = run(shared, request(@"GET", @"/once/433"));
    expect([askedOf(shared) isEqualToString:@"-,433,-"] && [sentField(@"x-context") isEqualToString:@"1,3"], @"YES without fields: sent again after asking anew");

    for (int withHeaders = 0; withHeaders < 2; withHeaders++)
    {
        shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) {
            NSMutableURLRequest *other = request(@"GET", @"/other");
            [other setValue:@"yes" forHTTPHeaderField:@"X-Other"];
            reply(YES, response == nil || withHeaders ? numbered(question) : nil, response != nil ? other : nil);
        });
        __block NSURLSessionTask *task = nil;
        result = runTask(configurationWith(shared), ^NSURLSessionTask *(NSURLSession *session) { return task = [session dataTaskWithRequest:request(@"GET", @"/s/433")]; });
        NSString *title = withHeaders ? @"YES with a request and fields" : @"YES with a request";
        expect([sent(@"line") isEqualToString:@"GET /s/433,GET /other"] && [sentField(@"x-other") isEqualToString:@"-,yes"] &&
            [askedOf(shared) isEqualToString:@"-,433,-"] && [sentField(@"x-context") isEqualToString:@"1,3"], [title stringByAppendingString:@": it is sent after asking anew"]);
        expectEqual([[[task currentRequest] URL] path], @"/other", @"it is the current request");
    }

    shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(response == nil || question < 7, numbered(question), nil); });
    result = run(shared, request(@"GET", @"/s/433"));
    expect([requests count] == 6 && [eventsOf(result) isEqualToString:@"response 433,end"], @"five answers of YES in a row: six requests");

    shared = record(@[ @200 ], no);
    result = run(shared, request(@"GET", @"/s/200"));
    expect([askedOf(shared) isEqualToString:@"-,200"] && [bodyOf(result) isEqualToString:@"body 200"], @"200 can be listed");
}

static void testRedirects(Script yes)
{
    for (int other = 0; other < 2; other++)
    {
        Record *shared = record(@[ @433 ], yes);
        Delegate *result = run(shared, request(@"GET", [NSString stringWithFormat:@"/to/302/%d/once/433", ports[other]]));
        expect([askedOf(shared) isEqualToString:@"-,-,433"] && [sentField(@"x-context") isEqualToString:@"1,2,3"] && [eventsOf(result) isEqualToString:@"response 200,end"],
            other ? @"asked again for a redirect to another origin" : @"asked again for a redirect");
    }
    Record *shared = record(@[ @433 ], yes);
    NSMutableURLRequest *post = request(@"POST", [NSString stringWithFormat:@"/to/307/%d/s/200", ports[0]]);
    [post setHTTPBody:bytes(@"hello")];
    run(shared, post);
    expect([sentField(@"x-context") isEqualToString:@"1,2"] && [sent(@"body") isEqualToString:@"hello,hello"], @"307 of a POST");

    shared = record(@[ @302 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(response == nil, nil, nil); });
    Delegate *result = run(shared, request(@"GET", [NSString stringWithFormat:@"/to/302/%d/s/200", ports[0]]));
    expect([requests count] == 1 && [eventsOf(result) isEqualToString:@"response 302,end"], @"NO to a listed 302: it is not followed");
}

static void testAuthentication(Script yes)
{
    Record *shared = record(@[ @433 ], yes);
    Delegate *result = run(shared, request(@"GET", @"/auth"));
    expect([eventsOf(result) isEqualToString:@"challenge,response 200,end"] && [askedOf(shared) isEqualToString:@"-,-"] && [sentField(@"x-context") isEqualToString:@"1,2"],
        @"a 401 that is not listed is a challenge; asked again for the request with the credential");
    shared = record(@[ @401 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { reply(response == nil, nil, nil); });
    result = run(shared, request(@"GET", @"/auth"));
    expect([eventsOf(result) isEqualToString:@"response 401,end"] && [askedOf(shared) isEqualToString:@"-,401"], @"NO to a listed 401: no challenge");
}

static void testBodies(Script yes)
{
    MakeTask upload = ^NSURLSessionTask *(NSURLSession *session) { return [session uploadTaskWithRequest:request(@"PUT", @"/once/433") fromData:bytes(@"12345678")]; };
    Record *shared = record(@[ @433 ], yes);
    Delegate *result = runTask(configurationWith(shared), upload);
    expect([sent(@"body") isEqualToString:@"12345678,12345678"] && [eventsOf(result) isEqualToString:@"response 200,end"], @"an upload task sends its body again");

    shared = record(@[ @433 ], yes);
    result = runTask(configurationWith(shared), ^NSURLSessionTask *(NSURLSession *session) { return [session uploadTaskWithStreamedRequest:request(@"POST", @"/once/433")]; });
    expect([sent(@"body") isEqualToString:@"stream 1,stream 2"] && [sentField(@"x-context") isEqualToString:@"1,2"], @"a streamed upload takes a new stream, not new fields");

    shared = record(@[ @433 ], yes);
    NSMutableURLRequest *post = request(@"POST", @"/once/433");
    [post setHTTPBodyStream:[NSInputStream inputStreamWithData:bytes(@"own")]];
    run(shared, post);
    expectEqual(sent(@"body"), @"own,stream 1", @"so does a request with a body stream");

    for (NSString *body in @[ @"other", @"" ])
    {
        shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) {
            NSMutableURLRequest *other = request(@"POST", @"/other");
            if ([body length] != 0)
                [other setHTTPBody:bytes(body)];
            reply(YES, nil, response != nil ? other : nil);
        });
        runTask(configurationWith(shared), upload);
        expectEqual(sent(@"body"), [@"12345678," stringByAppendingString:body], [body length] ? @"a given request brings its own body to an upload task" : @"or none");
    }
}

static void testTaskKinds(Script yes)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    Record *shared = record(@[ @433 ], yes);
    forgetRequests();
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configurationWith(shared)];
    [[session dataTaskWithRequest:request(@"GET", @"/once/433") completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        expect([(NSHTTPURLResponse *)response statusCode] == 200 && [data isEqual:bytes(@"body 200")] && error == nil, @"a data task with a completion handler");
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));

    forgetRequests();
    NSURLSessionTask *download = [session downloadTaskWithRequest:request(@"GET", @"/once/433") completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        expect([(NSHTTPURLResponse *)response statusCode] == 200 && [[NSData dataWithContentsOfURL:location] isEqual:bytes(@"body 200")] && error == nil, @"a download task");
        dispatch_semaphore_signal(done);
    }];
    [download resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));
    expect(shared->task == download && [sentField(@"x-context") isEqualToString:@"3,4"], @"the context gets the download task");
    [session finishTasksAndInvalidate];

    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]];
    [bytes(@"file") writeToFile:path atomically:YES];
    for (NSURL *url in @[ [NSURL fileURLWithPath:path], [NSURL URLWithString:@"data:,file"] ])
    {
        shared = record(@[ @200 ], yes);
        Delegate *result = run(shared, [NSURLRequest requestWithURL:url]);
        expect(shared->questions == 0 && [bodyOf(result) isEqualToString:@"file"], [NSString stringWithFormat:@"%@: URLs: the context is not asked", [url scheme]]);
    }
    unlink([path fileSystemRepresentation]);

    // The session's context counts, not one of a configuration the task adopts.
    for (int sessionHasOne = 0; sessionHasOne < 2; sessionHasOne++)
    {
        shared = record(@[ @433 ], yes);
        Record *adopted = record(@[ @433 ], yes);
        runTask(configurationWith(sessionHasOne ? shared : nil), ^NSURLSessionTask *(NSURLSession *owner) {
            NSURLSessionTask *task = [owner dataTaskWithRequest:request(@"GET", @"/s/200")];
            [task _adoptEffectiveConfiguration:configurationWith(adopted)];
            return task;
        });
        expect(shared->questions == sessionHasOne && adopted->questions == 0, @"the context of an adopted configuration is not asked");
    }
}

static void testWaiting(Script yes)
{
    // Answers after a while on another thread.
    Script late = ^(NSHTTPURLResponse *response, int question, Reply reply) {
        reply = [[reply copy] autorelease];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{ reply(YES, numbered(question), nil); });
    };
    Record *shared = record(@[ @433 ], late);
    Delegate *result = run(shared, request(@"GET", @"/once/433"));
    expect([eventsOf(result) isEqualToString:@"response 200,end"] && [sentField(@"x-context") isEqualToString:@"1,2"], @"late answers");

    for (int phase = 0; phase < 2; phase++)
    {
        shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) { (phase == 1 && response == nil ? yes : late)(response, question, reply); });
        forgetRequests();
        Delegate *delegate = [[[Delegate alloc] init] autorelease];
        NSURLSession *session = [NSURLSession sessionWithConfiguration:configurationWith(shared) delegate:delegate delegateQueue:nil];
        NSURLSessionTask *task = [session dataTaskWithRequest:request(@"GET", @"/s/433")];
        [task resume];
        for (int i = 0; i < 500 && [askedOf(shared) length] < (phase ? 5 : 1); i++)
            usleep(10000);
        NSDate *cancelled = [NSDate date];
        [task cancel];
        finish(delegate);
        BOOL atOnce = -[cancelled timeIntervalSinceNow] < 0.3;
        usleep(700000);
        expect(atOnce && [eventsOf(delegate) isEqualToString:@"error -999"] && [requests count] == phase,
            phase ? @"cancelled while asked about a response: ends at once, the late answer is ignored" : @"cancelled while asked before the request: ends at once, the late answer is ignored");
        [session finishTasksAndInvalidate];
    }

    NSString *titles[] = { @"no answer: the request timeout ends the task", @"no answer: the resource timeout ends the task",
        @"no answer about a response: the request timeout ends the task", @"no answer to a suspended task: the request timeout ends it" };
    for (int i = 0; i < 4; i++)
    {
        __block NSURLSessionTask *task = nil;
        shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) {
            if (i == 2 && response == nil)
                reply(YES, nil, nil);
            if (i == 3)
                [task suspend];
        });
        NSURLSessionConfiguration *configuration = configurationWith(shared);
        if (i == 1)
            [configuration setTimeoutIntervalForResource:1];
        else
            [configuration setTimeoutIntervalForRequest:1];
        result = runTask(configuration, ^NSURLSessionTask *(NSURLSession *session) { return task = [session dataTaskWithRequest:request(@"GET", @"/s/433")]; });
        expectEqual(eventsOf(result), @"error -1001", titles[i]);
    }
}

static void testCookies(Script yes)
{
    for (int resend = 0; resend < 2; resend++)
    {
        Record *shared = record(@[ @433 ], ^(NSHTTPURLResponse *response, int question, Reply reply) {
            // The second request goes where no cookie is set.
            reply(response == nil || resend, nil, response != nil ? request(@"GET", @"/s/200") : nil);
        });
        NSHTTPCookieStorage *storage = [[[NSHTTPCookieStorage alloc] _initWithIdentifier:[[NSProcessInfo processInfo] globallyUniqueString] private:true] autorelease];
        NSURLSessionConfiguration *configuration = configurationWith(shared);
        [configuration setHTTPCookieStorage:storage];
        runTask(configuration, ^NSURLSessionTask *(NSURLSession *session) { return [session dataTaskWithRequest:request(@"GET", @"/cookie/s/433")]; });
        if (resend)
            expect([[storage cookies] count] == 0 && [sentField(@"cookie") isEqualToString:@"-,-"], @"the cookies of a response that is not delivered are not stored");
        else
            expect([[storage cookies] count] == 1, @"those of one that is delivered are");
    }
}

int main(void)
{
    @autoreleasepool
    {
        requests = [[NSMutableArray alloc] init];
        counts = [[NSCountedSet alloc] init];
        startServer(0);
        startServer(1);
        Script yes = [[^(NSHTTPURLResponse *response, int question, Reply reply) { reply(YES, numbered(question), nil); } copy] autorelease];
        void (*tests[])(Script) = { testProperty, testRequestPhase, testStatusCodes, testResponsePhase, testRedirects, testAuthentication, testBodies, testTaskKinds, testWaiting, testCookies };
        for (size_t i = 0; i < sizeof(tests) / sizeof(tests[0]); i++)
        {
            @autoreleasepool
            {
                tests[i](yes);
            }
        }
    }
    printf(failures == 0 ? "PASS\n" : "%d failures\n", failures);
    return failures != 0;
}
