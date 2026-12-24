// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: loading through NSURLConnection writes nothing to standard error, neither for a response it stores
// in the URL cache, nor for one it does not store, nor when it answers a request from the cache. Same results on
// macOS 26.7.3 (x86_64). The server is a thread of this process on 127.0.0.1 and counts the requests it gets.
// No ARC.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int listener;
static volatile int requests;

static void *serve(void *unused)
{
    for (;;) {
        int client = accept(listener, NULL, NULL);
        if (client < 0)
            return NULL;
        char request[2048];
        ssize_t length = read(client, request, sizeof(request) - 1);
        request[length > 0 ? length : 0] = 0;
        requests++;
        const char *response = strstr(request, "GET /stored ")
            ? "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nCache-Control: max-age=3600\r\nConnection: close\r\n\r\nhello"
            : "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nhello";
        write(client, response, strlen(response));
        close(client);
    }
}

static int failed;

static void report(const char *name, BOOL ok)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    fflush(stdout);
    if (!ok)
        failed = 1;
}

static NSData *get(NSURL *url)
{
    NSURLResponse *response = nil;
    NSError *error = nil;
    return [NSURLConnection sendSynchronousRequest:[NSURLRequest requestWithURL:url] returningResponse:&response
                                             error:&error];
}

int main(void)
{
    @autoreleasepool {
        listener = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in address = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
        socklen_t addressLength = sizeof(address);
        if (bind(listener, (struct sockaddr *) &address, sizeof(address)) != 0 || listen(listener, 8) != 0) {
            perror("listen");
            return 1;
        }
        getsockname(listener, (struct sockaddr *) &address, &addressLength);
        pthread_t thread;
        pthread_create(&thread, NULL, serve, NULL);

        // responses of up to 5% of the disk capacity are stored
        char cacheDirectory[] = "/tmp/nsurlconnection-cache-quiet-store.XXXXXX";
        mkdtemp(cacheDirectory);
        NSString *cachePath = [NSString stringWithUTF8String:cacheDirectory];
        NSURLCache *cache = [[[NSURLCache alloc] initWithMemoryCapacity:1 << 20 diskCapacity:10 << 20
                                                               diskPath:cachePath] autorelease];
        [NSURLCache setSharedURLCache:cache];
        NSURL *stored = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/stored", ntohs(address.sin_port)]];
        NSURL *unstored = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/unstored", ntohs(address.sin_port)]];

        // standard error goes to a file while loading
        char path[] = "/tmp/nsurlconnection-cache-quiet.XXXXXX";
        int capture = mkstemp(path);
        fflush(stderr);
        int savedStderr = dup(2);
        dup2(capture, 2);

        NSData *first = get(stored);
        NSData *second = get(stored);
        NSData *third = get(unstored);
        int served = requests;

        fflush(stderr);
        dup2(savedStderr, 2);
        close(savedStderr);
        off_t written = lseek(capture, 0, SEEK_END);
        close(capture);
        unlink(path);

        [cache removeAllCachedResponses];
        [[NSFileManager defaultManager] removeItemAtPath:cachePath error:NULL];

        NSData *hello = [@"hello" dataUsingEncoding:NSASCIIStringEncoding];
        report("every load gets its data", [first isEqualToData:hello] && [second isEqualToData:hello] &&
                                               [third isEqualToData:hello]);
        report("the second load of the stored response is answered from the cache", served == 2);
        report("nothing is written to standard error", written == 0);
        if (written != 0)
            printf("(%lld bytes on standard error)\n", (long long) written);
    }
    return failed;
}
