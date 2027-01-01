/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// HTTPMaximumConnectionsPerHost: how many requests of one session a server sees at the same time. 6 by default.
#include "loopback-http-server.h"

static void answer(int fd, const char *path, const char *head)
{
    if (strncmp(path, "/hold", 5) == 0)
        for (;;)
        {
            char byte;
            if (read(fd, &byte, 1) <= 0)
                return;
        }
    usleep(150000);
    writeText(fd, @"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok");
}

static int loadTogether(NSInteger limit, int tasks)
{
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    if (limit != 0)
        [configuration setHTTPMaximumConnectionsPerHost:limit];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int good = 0;
    pthread_mutex_lock(&serverLock);
    mostOpenRequests = 0;
    pthread_mutex_unlock(&serverLock);
    for (int i = 0; i < tasks; i++)
    {
        [[session dataTaskWithURL:serverURL([NSString stringWithFormat:@"/%d", i]) completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error == nil && [data length] == 2)
                good++;
            dispatch_semaphore_signal(done);
        }] resume];
    }
    for (int i = 0; i < tasks; i++)
        CHECK(waitFor(done), "limit %ld: task %d did not complete", (long)limit, i);
    CHECK(good == tasks, "limit %ld: %d of %d tasks loaded", (long)limit, good, tasks);
    [session finishTasksAndInvalidate];
    usleep(100000);
    pthread_mutex_lock(&serverLock);
    int most = mostOpenRequests;
    pthread_mutex_unlock(&serverLock);
    return most;
}

int main(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    startServer();
    CHECK([[NSURLSessionConfiguration defaultSessionConfiguration] HTTPMaximumConnectionsPerHost] == 6, "default");
    int most = loadTogether(0, 14);
    CHECK(most == 6, "default: %d requests at once", most);
    most = loadTogether(2, 6);
    CHECK(most == 2, "limit 2: %d requests at once", most);
    most = loadTogether(1, 3);
    CHECK(most == 1, "limit 1: %d requests at once", most);

    // a waiting task can be cancelled, and a cancelled one makes room
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    [configuration setHTTPMaximumConnectionsPerHost:1];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    static NSInteger codes[3] = { 1, 1, 1 };
    NSURLSessionTask *tasks[3];
    for (int i = 0; i < 3; i++)
    {
        tasks[i] = [session dataTaskWithURL:serverURL(i < 2 ? @"/hold" : @"/last") completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            codes[i] = [error code];
            dispatch_semaphore_signal(done);
        }];
        [tasks[i] resume];
        usleep(100000);
    }
    CHECK(requestsFor("/hold") == 1 && requestsFor("/last") == 0, "%d held requests, %d behind them", requestsFor("/hold"), requestsFor("/last"));
    [tasks[1] cancel];
    CHECK(waitFor(done) && codes[1] == NSURLErrorCancelled, "the waiting task: %ld", (long)codes[1]);
    [tasks[0] cancel];
    CHECK(waitFor(done) && codes[0] == NSURLErrorCancelled, "the running task: %ld", (long)codes[0]);
    CHECK(waitFor(done) && codes[2] == 0, "the last task: %ld", (long)codes[2]);
    CHECK(requestsFor("/hold") == 1, "the cancelled task was sent");
    [session invalidateAndCancel];
    [pool drain];
    return finish();
}
