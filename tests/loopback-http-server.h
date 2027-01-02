/*
 * Copyright (C) 2027 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// A small HTTP server on a loopback port inside the test process, for the URL session tests. It answers each request on a new
// connection with what the test's answer() writes, and keeps the request heads.
#ifndef LOOPBACK_HTTP_SERVER_H
#define LOOPBACK_HTTP_SERVER_H

#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

static int serverPort;
static pthread_mutex_t serverLock = PTHREAD_MUTEX_INITIALIZER;
static char *requestHeads[256];
static int requestCount;
static int openRequests, mostOpenRequests;

// Writes the answer to the request; the connection is closed afterwards. Runs on a thread of the connection.
static void answer(int fd, const char *path, const char *head);

static int checks, failures;
#define CHECK(condition, ...) do { \
    checks++; \
    if (!(condition)) { \
        failures++; \
        printf("FAIL line %d: ", __LINE__); \
        printf(__VA_ARGS__); \
        printf("\n"); \
    } \
} while (0)

static __attribute__((unused)) const char *text(id object)
{
    return object != nil ? [[object description] UTF8String] : "(nil)";
}

static __attribute__((unused)) BOOL writeBytes(int fd, const void *bytes, size_t length)
{
    while (length != 0)
    {
        ssize_t count = write(fd, bytes, length);
        if (count <= 0)
            return NO;
        bytes = (const char *)bytes + count;
        length -= count;
    }
    return YES;
}

static __attribute__((unused)) void writeText(int fd, NSString *string)
{
    const char *bytes = [string UTF8String];
    writeBytes(fd, bytes, strlen(bytes));
}

// The value of a header field in a request head, or nil.
static __attribute__((unused)) NSString *headerField(const char *head, const char *name)
{
    size_t length = strlen(name);
    for (const char *line = strstr(head, "\r\n"); line != NULL; line = strstr(line, "\r\n"))
    {
        line += 2;
        if (strncasecmp(line, name, length) != 0 || line[length] != ':')
            continue;
        const char *value = line + length + 1;
        while (*value == ' ')
            value++;
        return [[[NSString alloc] initWithBytes:value length:strcspn(value, "\r\n") encoding:NSISOLatin1StringEncoding] autorelease];
    }
    return nil;
}

static __attribute__((unused)) int requestsFor(const char *path)
{
    int count = 0;
    pthread_mutex_lock(&serverLock);
    for (int i = 0; i < requestCount; i++)
    {
        const char *start = strchr(requestHeads[i], ' ');
        if (start != NULL && strncmp(start + 1, path, strlen(path)) == 0 && start[1 + strlen(path)] == ' ')
            count++;
    }
    pthread_mutex_unlock(&serverLock);
    return count;
}

static void *serveConnection(void *argument)
{
    int fd = (int)(intptr_t)argument;
    char head[8192];
    size_t length = 0;
    while (length < sizeof(head) - 1)
    {
        ssize_t count = read(fd, head + length, 1);
        if (count <= 0)
            break;
        length += count;
        head[length] = '\0';
        if (length >= 4 && strcmp(head + length - 4, "\r\n\r\n") == 0)
            break;
    }
    head[length] = '\0';
    char path[1024] = "";
    if (length != 0 && sscanf(head, "%*s %1023s", path) == 1)
    {
        pthread_mutex_lock(&serverLock);
        if (requestCount < 256)
            requestHeads[requestCount++] = strdup(head);
        if (++openRequests > mostOpenRequests)
            mostOpenRequests = openRequests;
        pthread_mutex_unlock(&serverLock);
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        answer(fd, path, head);
        [pool drain];
        pthread_mutex_lock(&serverLock);
        openRequests--;
        pthread_mutex_unlock(&serverLock);
    }
    shutdown(fd, SHUT_WR);
    close(fd);
    return NULL;
}

static void *acceptConnections(void *argument)
{
    int listener = (int)(intptr_t)argument;
    for (;;)
    {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0)
            continue;
        pthread_t thread;
        if (pthread_create(&thread, NULL, serveConnection, (void *)(intptr_t)fd) == 0)
            pthread_detach(thread);
    }
    return NULL;
}

static int listenOnLoopback(int *port)
{
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t length = sizeof(address);
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(listener, 32) != 0 ||
        getsockname(listener, (struct sockaddr *)&address, &length) != 0)
    {
        perror("loopback server");
        exit(1);
    }
    *port = ntohs(address.sin_port);
    return listener;
}

static __attribute__((unused)) void startServer(void)
{
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stdout, NULL, _IOLBF, 0);
    int listener = listenOnLoopback(&serverPort);
    pthread_t thread;
    pthread_create(&thread, NULL, acceptConnections, (void *)(intptr_t)listener);
    // a completion handler that is never called must not hang the test
    alarm(60);
}

static __attribute__((unused)) NSURL *serverURL(NSString *path)
{
    return [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d%@", serverPort, path]];
}

// Waits for the semaphore; NO after ten seconds.
static __attribute__((unused)) BOOL waitFor(dispatch_semaphore_t semaphore)
{
    return dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 10 * (int64_t)NSEC_PER_SEC)) == 0;
}

static __attribute__((unused)) int finish(void)
{
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}

#endif
