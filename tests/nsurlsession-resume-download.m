/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// Resume data of a cancelled download, and the task that continues it.
//
// Documented: cancelByProducingResumeData: gives the data if the download can be resumed, nil otherwise; the task made from it
// asks for the rest, tells the delegate with didResumeAtOffset:expectedTotalBytes:, and gives the complete file. Downloads can be
// resumed if the request is a GET, the server sent an ETag or Last-Modified field and supports byte ranges.
#include "loopback-http-server.h"

enum { total = 600000, half = 300000 };
static unsigned char content[total];
static volatile BOOL holds = YES, drops = NO;
static const char *version = "\"v1\"";

static void answer(int fd, const char *path, const char *head)
{
    NSString *range = headerField(head, "Range");
    NSString *condition = headerField(head, "If-Range");
    long start = 0;
    if (range != nil && (condition == nil || strcmp([condition UTF8String], version) == 0))
        sscanf([range UTF8String], "bytes=%ld-", &start);
    if (strcmp(path, "/ignores-range") == 0)
        start = 0;
    NSMutableString *fields = [NSMutableString string];
    if (start != 0)
        [fields appendFormat:@"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes %ld-%d/%d\r\n", start, total - 1, total];
    else
        [fields appendString:@"HTTP/1.1 200 OK\r\n"];
    if (strcmp(path, "/no-validator") != 0)
        [fields appendFormat:@"ETag: %s\r\n", version];
    if (strcmp(path, "/no-ranges") != 0)
        [fields appendString:@"Accept-Ranges: bytes\r\n"];
    [fields appendFormat:@"Content-Type: application/octet-stream\r\nContent-Length: %ld\r\nConnection: close\r\n\r\n", total - start];
    writeText(fd, fields);
    if (start == 0 && holds)
    {
        writeBytes(fd, content, half);
        if (drops)
            return;
        // until the client goes away
        char byte;
        read(fd, &byte, 1);
        return;
    }
    writeBytes(fd, content + start, total - start);
}

@interface Delegate : NSObject <NSURLSessionDownloadDelegate> {
@public
    dispatch_semaphore_t _progressed, _completed, _invalid;
    int64_t _written, _resumedAt, _resumedTotal;
    NSData *_file;
    NSError *_error;
    int _finishedFiles;
}
@end

@implementation Delegate
- (id)init
{
    self = [super init];
    _progressed = dispatch_semaphore_create(0);
    _completed = dispatch_semaphore_create(0);
    _invalid = dispatch_semaphore_create(0);
    _resumedAt = -1;
    return self;
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didWriteData:(int64_t)bytes totalBytesWritten:(int64_t)written totalBytesExpectedToWrite:(int64_t)expected
{
    _written = written;
    if (written >= half)
        dispatch_semaphore_signal(_progressed);
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didResumeAtOffset:(int64_t)offset expectedTotalBytes:(int64_t)expected
{
    _resumedAt = offset;
    _resumedTotal = expected;
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didFinishDownloadingToURL:(NSURL *)location
{
    _finishedFiles++;
    _file = [[NSData alloc] initWithContentsOfURL:location];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    _error = [error retain];
    dispatch_semaphore_signal(_completed);
}
- (void)URLSession:(NSURLSession *)session didBecomeInvalidWithError:(NSError *)error
{
    dispatch_semaphore_signal(_invalid);
}
@end

// Downloads the first half of the path and cancels. Returns the resume data and, in *delegate, what the delegate was told.
static NSData *interrupted(NSString *path, BOOL plainCancel, Delegate **told)
{
    holds = YES;
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    *told = delegate;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration] delegate:delegate delegateQueue:nil];
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:serverURL(path)];
    [task resume];
    CHECK(waitFor(delegate->_progressed), "%s: no progress", [path UTF8String]);
    __block NSData *resumeData = nil;
    if (plainCancel)
    {
        [task cancel];
    }
    else
    {
        dispatch_semaphore_t answered = dispatch_semaphore_create(0);
        [task cancelByProducingResumeData:^(NSData *data) {
            resumeData = [data retain];
            dispatch_semaphore_signal(answered);
        }];
        CHECK(waitFor(answered), "%s: the resume data handler was not called", [path UTF8String]);
    }
    CHECK(waitFor(delegate->_completed), "%s: the task did not complete", [path UTF8String]);
    CHECK([delegate->_error code] == NSURLErrorCancelled, "%s: error %s", [path UTF8String], text(delegate->_error));
    CHECK(delegate->_finishedFiles == 0, "%s: a file of a cancelled download", [path UTF8String]);
    NSData *inError = [[delegate->_error userInfo] objectForKey:NSURLSessionDownloadTaskResumeData];
    printf("%s: resume data %s, in the error %s\n", [path UTF8String], resumeData != nil ? "yes" : "no", inError != nil ? "yes" : "no");
    if (!plainCancel)
        CHECK((resumeData != nil) == (inError != nil), "%s: handler and error differ", [path UTF8String]);
    [session finishTasksAndInvalidate];
    CHECK(waitFor(delegate->_invalid), "%s: the session did not become invalid", [path UTF8String]);
    return [resumeData autorelease];
}

static void resumed(const char *what, NSString *path, NSData *data, int64_t offset)
{
    holds = NO;
    Delegate *delegate = [[[Delegate alloc] init] autorelease];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration] delegate:delegate delegateQueue:nil];
    NSURLSessionDownloadTask *task = [session downloadTaskWithResumeData:data];
    // macOS 10.14.4 has no request here, 26.7.3 and 27.3 have
    CHECK([task originalRequest] == nil || [[[task originalRequest] URL] isEqual:serverURL(path)], "%s: original request %s", what, text([task originalRequest]));
    int before = requestCount;
    [task resume];
    CHECK(waitFor(delegate->_completed), "%s: the task did not complete", what);
    CHECK(delegate->_error == nil, "%s: error %s", what, text(delegate->_error));
    CHECK(delegate->_resumedAt == offset, "%s: resumed at %lld", what, delegate->_resumedAt);
    CHECK(delegate->_resumedTotal == total, "%s: expected total %lld", what, delegate->_resumedTotal);
    CHECK([delegate->_file length] == total && memcmp([delegate->_file bytes], content, total) == 0, "%s: %lu bytes, or other ones", what, (unsigned long)[delegate->_file length]);
    CHECK([task countOfBytesReceived] == total, "%s: received %lld", what, [task countOfBytesReceived]);
    printf("%s: received %lld expected %lld status %ld written %lld\n", what, [task countOfBytesReceived], [task countOfBytesExpectedToReceive],
        (long)[(NSHTTPURLResponse *)[task response] statusCode], delegate->_written);
    if (requestCount > before)
    {
        const char *head = requestHeads[before];
        printf("%s: Range '%s' If-Range '%s'\n", what, text(headerField(head, "Range")), text(headerField(head, "If-Range")));
        CHECK(headerField(head, "Range") != nil, "%s: no Range field", what);
        CHECK([headerField(head, "If-Range") isEqual:@"\"v1\""], "%s: no If-Range field", what);
    }
    [session invalidateAndCancel];
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    for (int i = 0; i < total; i++)
        content[i] = (unsigned char)(i * 7 % 251);
    startServer();

    Delegate *told;
    NSData *data = interrupted(@"/file", NO, &told);
    CHECK(data != nil, "no resume data for a resumable download");
    if (data != nil)
    {
        resumed("resume", @"/file", data, half);
        // the same data again: the first part is not used up by the first try, or the download starts over
        holds = NO;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        NSURLSessionDownloadTask *again = [[NSURLSession sharedSession] downloadTaskWithResumeData:data completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            printf("second use: %s, error %s\n", location != nil ? "a file" : "no file", text(error));
            CHECK((location != nil) != (error != nil), "second use: neither a file nor an error");
            dispatch_semaphore_signal(done);
        }];
        [again resume];
        CHECK(waitFor(done), "second use: the completion handler was not called");
    }

    // the file changed meanwhile: the server sends all of it
    data = interrupted(@"/file", NO, &told);
    version = "\"v2\"";
    if (data != nil)
        resumed("changed", @"/file", data, 0);
    version = "\"v1\"";

    data = interrupted(@"/ignores-range", NO, &told);
    if (data != nil)
        resumed("range ignored", @"/ignores-range", data, 0);

    CHECK(interrupted(@"/no-validator", NO, &told) == nil, "resume data without a validator");
    // the server need not say that it knows ranges
    CHECK(interrupted(@"/no-ranges", NO, &told) != nil, "no resume data without Accept-Ranges");

    // the connection fails: the data is in the error
    holds = drops = YES;
    Delegate *dropped = [[[Delegate alloc] init] autorelease];
    NSURLSession *droppedSession = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration] delegate:dropped delegateQueue:nil];
    [[droppedSession downloadTaskWithURL:serverURL(@"/file")] resume];
    CHECK(waitFor(dropped->_completed), "dropped: the task did not complete");
    data = [[dropped->_error userInfo] objectForKey:NSURLSessionDownloadTaskResumeData];
    printf("dropped: error %ld, resume data %s\n", (long)[dropped->_error code], data != nil ? "yes" : "no");
    CHECK(dropped->_error != nil && data != nil, "dropped: %s", text(dropped->_error));
    drops = NO;
    if (data != nil)
        resumed("dropped", @"/file", data, half);
    [droppedSession invalidateAndCancel];

    interrupted(@"/file", YES, &told);

    // before the task started
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:serverURL(@"/file")];
    [task cancelByProducingResumeData:^(NSData *resumeData) {
        CHECK(resumeData == nil, "resume data of a task that never ran");
        dispatch_semaphore_signal(done);
    }];
    CHECK(waitFor(done), "never ran: the handler was not called");

    // data that is no resume data
    @try
    {
        task = [session downloadTaskWithResumeData:[@"not resume data" dataUsingEncoding:NSUTF8StringEncoding] completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            printf("garbage: error %s %ld\n", [[error domain] UTF8String], (long)[error code]);
            CHECK(location == nil && error != nil, "garbage: no error");
            dispatch_semaphore_signal(done);
        }];
        printf("garbage: task %s, request %s\n", task != nil ? "yes" : "nil", text([task originalRequest]));
        [task resume];
        if (task != nil)
            CHECK(waitFor(done), "garbage: the completion handler was not called");
    }
    @catch (NSException *exception)
    {
        printf("garbage: %s\n", [[exception name] UTF8String]);
    }
    [pool drain];
    return finish();
}
