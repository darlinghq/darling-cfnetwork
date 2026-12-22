// Guest test: CFURLCache lets go of a response once it no longer stores it: after a removal, and after a store that
// fails. Seen through the retain count of the response, and for a failed store through the files in the directory.
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct _CFURLCache* CFURLCacheRef;
extern CFURLCacheRef CFURLCacheCreate(CFAllocatorRef, size_t, size_t, CFStringRef);
typedef const struct _CFURLRequest* CFURLRequestRef;
typedef const struct _CFURLResponse* CFURLResponseRef;
typedef struct _CFCachedURLResponse* CFCachedURLResponseRef;
extern CFURLRequestRef CFURLRequestCreate(CFAllocatorRef, CFURLRef, CFIndex, CFTimeInterval);
extern CFURLResponseRef CFURLResponseCreate(CFAllocatorRef, CFURLRef, CFStringRef, int64_t, CFStringRef);
extern CFCachedURLResponseRef CFCachedURLResponseCreate(CFAllocatorRef, CFURLResponseRef, CFTypeRef, CFDictionaryRef, CFIndex);
extern Boolean CFURLCacheAddCachedResponseForRequest(CFURLCacheRef, CFCachedURLResponseRef, CFURLRequestRef);
extern void CFURLCacheRemoveCachedResponseForRequest(CFURLCacheRef, CFURLRequestRef);
extern CFCachedURLResponseRef CFURLCacheCopyResponseForRequest(CFURLCacheRef, CFURLRequestRef);

static int failures;

static void expect(int condition, const char* label)
{
    printf("%s %s\n", condition ? "PASS" : "FAIL", label);
    failures += !condition;
}

static CFURLRequestRef request;

static int isEmpty(const char* path)
{
    DIR* dir = opendir(path);
    if (!dir) {
        return 0;
    }
    int empty = 1;
    for (struct dirent* entry; (entry = readdir(dir));) {
        if (strcmp(entry->d_name, ".") && strcmp(entry->d_name, "..")) {
            empty = 0;
        }
    }
    closedir(dir);
    return empty;
}

static CFCachedURLResponseRef createResponse(CFDictionaryRef userInfo)
{
    CFURLRef url = CFURLCreateWithString(kCFAllocatorDefault, CFSTR("http://example.org/"), NULL);
    if (!request) {
        request = CFURLRequestCreate(kCFAllocatorDefault, url, 0, 60);
    }
    CFURLResponseRef response = CFURLResponseCreate(kCFAllocatorDefault, url, CFSTR("text/plain"), 4, NULL);
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, (const UInt8*)"body", 4);
    CFCachedURLResponseRef cached = CFCachedURLResponseCreate(kCFAllocatorDefault, response, data, userInfo, 0 /* allowed */);
    CFRelease(data);
    CFRelease(response);
    CFRelease(url);
    return cached;
}

int main(void)
{
    char directoryTemplate[] = "/tmp/cfurlcache-release.XXXXXX";
    char* directory = mkdtemp(directoryTemplate);
    if (!directory) {
        puts("FAIL mkdtemp");
        return 1;
    }
    CFStringRef path = CFStringCreateWithCString(kCFAllocatorDefault, directory, kCFStringEncodingUTF8);
    CFURLCacheRef cache = CFURLCacheCreate(kCFAllocatorDefault, 1 << 20, 4 << 20, path);
    CFCachedURLResponseRef cached = createResponse(NULL);
    CFIndex held = CFGetRetainCount(cached);

    expect(CFURLCacheAddCachedResponseForRequest(cache, cached, request), "a response is stored");
    expect(CFGetRetainCount(cached) > held, "the cache holds the stored response");
    CFURLCacheRemoveCachedResponseForRequest(cache, request);
    expect(CFGetRetainCount(cached) == held, "a removed response is released");
    CFRelease(cached);

    // A URL is not a property list value: the entry's files are made, then writing its description fails.
    CFTypeRef key = CFSTR("url");
    CFTypeRef value = CFURLCreateWithString(kCFAllocatorDefault, CFSTR("http://example.org/"), NULL);
    CFDictionaryRef userInfo = CFDictionaryCreate(kCFAllocatorDefault, &key, &value, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    cached = createResponse(userInfo);
    held = CFGetRetainCount(cached);
    expect(isEmpty(directory), "the removal left no files");
    expect(!CFURLCacheAddCachedResponseForRequest(cache, cached, request), "a user info that cannot be written fails the store");
    CFCachedURLResponseRef found = CFURLCacheCopyResponseForRequest(cache, request);
    expect(found == NULL, "nothing was stored");
    if (found) {
        CFRelease(found);
    }
    expect(CFGetRetainCount(cached) == held, "the response of the failed store is released");
    expect(isEmpty(directory), "the failed store leaves no files");
    CFRelease(cached);
    CFRelease(userInfo);
    CFRelease(value);

    // The removal left the directory empty; without it no file can be made.
    expect(rmdir(directory) == 0, "the cache directory is removed");
    cached = createResponse(NULL);
    held = CFGetRetainCount(cached);
    expect(!CFURLCacheAddCachedResponseForRequest(cache, cached, request), "the store fails without the directory");
    expect(CFGetRetainCount(cached) == held, "a response that was not stored is released");

    CFRelease(cached);
    CFRelease(cache);
    CFRelease(path);
    return failures ? 1 : 0;
}
