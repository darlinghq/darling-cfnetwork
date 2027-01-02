/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// The progress object of a session task, and what the task does when it is cancelled or paused.
#include "loopback-http-server.h"

static volatile BOOL holds = YES;

static void answer(int fd, const char *path, const char *head)
{
    if (strcmp(path, "/upload") == 0)
    {
        // the client sends 8 MB: half of it is read before the rest
        char *body = malloc(65536);
        long length = 0;
        ssize_t count;
        while (length < (8 << 20))
        {
            while (holds && length >= (4 << 20))
                usleep(20000);
            count = read(fd, body, 65536);
            if (count <= 0)
                break;
            length += count;
        }
        free(body);
    }
    writeText(fd, @"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 200000\r\nConnection: close\r\n\r\n");
    char *bytes = calloc(1, 100000);
    writeBytes(fd, bytes, 100000);
    while (holds)
        usleep(20000);
    writeBytes(fd, bytes, 100000);
    free(bytes);
}

static double waitForFraction(NSProgress *progress, double fraction)
{
    for (int i = 0; i < 250 && [progress fractionCompleted] < fraction; i++)
        usleep(20000);
    return [progress fractionCompleted];
}

static NSURLSessionTask *start(NSURLSession *session, NSProgress **progress, dispatch_semaphore_t done, NSInteger *code)
{
    holds = YES;
    NSURLSessionTask *task = [session dataTaskWithURL:serverURL(@"/") completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        *code = [error code];
        dispatch_semaphore_signal(done);
    }];
    *progress = [task progress];
    printf("before: total %lld completed %lld cancellable %d pausable %d\n", [*progress totalUnitCount], [*progress completedUnitCount], [*progress isCancellable], [*progress isPausable]);
    CHECK(*progress != nil && *progress == [task progress], "the progress object changes");
    [task resume];
    return task;
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    startServer();
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSInteger code = 1;
    NSProgress *progress;

    NSURLSessionTask *task = start(session, &progress, done, &code);
    double fraction = waitForFraction(progress, 0.3);
    printf("half: fraction %.3f total %lld completed %lld\n", fraction, [progress totalUnitCount], [progress completedUnitCount]);
    CHECK(fraction > 0.3 && fraction < 0.99, "half: %f", fraction);
    [progress pause];
    usleep(200000);
    printf("progress paused: task state %ld\n", (long)[task state]);
    CHECK([task state] == NSURLSessionTaskStateSuspended, "pausing the progress did not suspend the task: %ld", (long)[task state]);
    [progress resume];
    usleep(200000);
    CHECK([task state] == NSURLSessionTaskStateRunning, "resuming the progress did not resume the task: %ld", (long)[task state]);
    holds = NO;
    CHECK(waitFor(done) && code == 0, "error %ld", (long)code);
    printf("end: fraction %.3f total %lld completed %lld finished %d\n", [progress fractionCompleted], [progress totalUnitCount], [progress completedUnitCount], [progress isFinished]);
    CHECK([progress fractionCompleted] == 1.0, "end: %f", [progress fractionCompleted]);

    task = start(session, &progress, done, &code);
    waitForFraction(progress, 0.3);
    [progress cancel];
    CHECK(waitFor(done) && code == NSURLErrorCancelled, "cancelling the progress: %ld", (long)code);
    CHECK([task state] == NSURLSessionTaskStateCompleted, "state %ld", (long)[task state]);

    task = start(session, &progress, done, &code);
    waitForFraction(progress, 0.3);
    [task cancel];
    CHECK(waitFor(done) && code == NSURLErrorCancelled, "cancelling the task: %ld", (long)code);
    printf("task cancelled: progress cancelled %d fraction %.3f\n", [progress isCancelled], [progress fractionCompleted]);

    // asked for when the task is running, or done
    holds = NO;
    task = [session dataTaskWithURL:serverURL(@"/") completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) { dispatch_semaphore_signal(done); }];
    [task resume];
    CHECK(waitFor(done), "the task did not complete");
    printf("first asked after the end: %f\n", [[task progress] fractionCompleted]);

    // the body that an upload task sends counts more than the answer
    holds = YES;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:serverURL(@"/upload")];
    [request setHTTPMethod:@"POST"];
    task = [session uploadTaskWithRequest:request fromData:[NSMutableData dataWithLength:8 << 20] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) { dispatch_semaphore_signal(done); }];
    progress = [task progress];
    [task resume];
    fraction = waitForFraction(progress, 0.3);
    printf("upload: fraction %.3f, sent %lld of %lld\n", fraction, [task countOfBytesSent], [task countOfBytesExpectedToSend]);
#ifdef DARLING
    // macOS 27.3 stays at 0 until the body is sent
    CHECK(fraction > 0.3 && fraction < 0.99, "upload: %f", fraction);
#endif
    holds = NO;
    CHECK(waitFor(done) && [progress fractionCompleted] == 1.0, "the end of the upload: %f", [progress fractionCompleted]);
    [session invalidateAndCancel];
    [pool drain];
    return finish();
}
