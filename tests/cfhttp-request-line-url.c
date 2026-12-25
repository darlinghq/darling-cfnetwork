// Copyright (C) 2026 Lubos Dolezel
//
// CFLAGS: -framework CoreFoundation -framework CFNetwork
//
// The request line of CFHTTPMessageCreateRequest for URLs with and without a path, as macOS 26.7.3
// writes it (observed through CFHTTPMessageCopySerializedMessage). A data: URL used to be written
// before the start of the buffer it was copied into. The messages are made with an allocator that
// checks the bytes around each block, which covers the URLs too long for the buffer on the stack.
#include <CFNetwork/CFNetwork.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { GUARD = 64, PATTERN = 0xa5 };

static int overruns;

struct header {
    size_t size;
    size_t pad;
};

static void *guardAllocate(CFIndex size, CFOptionFlags hint, void *info)
{
    unsigned char *block = malloc(sizeof(struct header) + 2 * GUARD + size);
    ((struct header *)block)->size = size;
    memset(block + sizeof(struct header), PATTERN, 2 * GUARD + size);
    return block + sizeof(struct header) + GUARD;
}

static void guardDeallocate(void *ptr, void *info)
{
    unsigned char *block = (unsigned char *)ptr - GUARD - sizeof(struct header);
    size_t size = ((struct header *)block)->size;
    for (size_t i = 0; i < GUARD; i++) {
        if (((unsigned char *)ptr)[-1 - (long)i] != PATTERN || ((unsigned char *)ptr)[size + i] != PATTERN) {
            overruns++;
            break;
        }
    }
    free(block);
}

static void *guardReallocate(void *ptr, CFIndex size, CFOptionFlags hint, void *info)
{
    unsigned char *old = (unsigned char *)ptr - GUARD - sizeof(struct header);
    size_t oldSize = ((struct header *)old)->size;
    void *fresh = guardAllocate(size, hint, info);
    memcpy(fresh, ptr, oldSize < (size_t)size ? oldSize : (size_t)size);
    guardDeallocate(ptr, info);
    return fresh;
}

static int failures;

static void check(CFAllocatorRef allocator, const char *text, const char *target)
{
    CFURLRef url = CFURLCreateWithBytes(NULL, (const UInt8 *)text, strlen(text), kCFStringEncodingUTF8, NULL);
    CFHTTPMessageRef message = CFHTTPMessageCreateRequest(allocator, CFSTR("GET"), url, kCFHTTPVersion1_1);
    CFDataRef data = message ? CFHTTPMessageCopySerializedMessage(message) : NULL;
    size_t size = strlen(target) + 64;
    char *expected = malloc(size);
    snprintf(expected, size, "GET %s HTTP/1.1\r\n\r\n", target);

    if (!data || (size_t)CFDataGetLength(data) != strlen(expected) ||
        memcmp(CFDataGetBytePtr(data), expected, strlen(expected)) != 0) {
        printf("FAIL %.60s: \"%.*s\"\n", text, data ? (int)(CFDataGetLength(data) < 80 ? CFDataGetLength(data) : 80) : 0,
               data ? (const char *)CFDataGetBytePtr(data) : "");
        failures++;
    } else {
        printf("ok %.60s\n", text);
    }
    free(expected);
    if (data)
        CFRelease(data);
    if (message)
        CFRelease(message);
    CFRelease(url);
}

int main(void)
{
    static const char *const whole[] = {"data:text/plain,hi", "data:,", "mailto:a@b.example", "about:blank", "x:", "urn:a:b#f"};
    static const char *const parts[][2] = {
        {"http://example.test", "/"}, {"http://example.test?q=1", "/?q=1"}, {"http://example.test#f", "/"},
        {"http://example.test/a/b?q#f", "/a/b?q"}, {"file:///tmp/a#f", "/tmp/a"}, {"relative/only", "relative/only"},
        {"?q", "/?q"}, {"#f", "/"},
    };
    CFAllocatorContext context = {0, NULL, NULL, NULL, NULL, guardAllocate, guardReallocate, guardDeallocate, NULL};
    CFAllocatorRef allocator = CFAllocatorCreate(NULL, &context);
    char longData[2000];

    for (size_t i = 0; i < sizeof(whole) / sizeof(*whole); i++)
        check(allocator, whole[i], whole[i]);
    for (size_t i = 0; i < sizeof(parts) / sizeof(*parts); i++)
        check(allocator, parts[i][0], parts[i][1]);

    memcpy(longData, "data:,", 6);
    memset(longData + 6, 'a', sizeof(longData) - 7);
    longData[sizeof(longData) - 1] = 0;
    check(allocator, longData, longData);

    if (overruns) {
        printf("FAIL %d blocks were written outside their bounds\n", overruns);
        failures++;
    }
    printf("%s\n", failures ? "FAILED" : "ALL PASSED");
    return failures != 0;
}
