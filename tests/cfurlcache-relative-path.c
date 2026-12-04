// guest test: a cache created with a relative or empty path
// keeps its files under $CACHEDIR/NSURLCache, not in the working directory; a
// cache without a directory keeps the responses it stores in memory.
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <ftw.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct _CFURLCache* CFURLCacheRef;
extern CFURLCacheRef CFURLCacheCreate(CFAllocatorRef, size_t, size_t, CFStringRef);
extern CFStringRef _CFURLCacheCopyCacheDirectory(CFURLCacheRef);
typedef const struct _CFURLRequest* CFURLRequestRef;
typedef const struct _CFURLResponse* CFURLResponseRef;
typedef struct _CFCachedURLResponse* CFCachedURLResponseRef;
extern CFURLRequestRef CFURLRequestCreate(CFAllocatorRef, CFURLRef, CFIndex, CFTimeInterval);
extern CFURLResponseRef CFURLResponseCreate(CFAllocatorRef, CFURLRef, CFStringRef, int64_t, CFStringRef);
extern CFCachedURLResponseRef CFCachedURLResponseCreate(CFAllocatorRef, CFURLResponseRef, CFTypeRef, CFDictionaryRef, CFIndex);
extern Boolean CFURLCacheAddCachedResponseForRequest(CFURLCacheRef, CFCachedURLResponseRef, CFURLRequestRef);
extern CFCachedURLResponseRef CFURLCacheCopyResponseForRequest(CFURLCacheRef, CFURLRequestRef);

static int failures;

static void expect(int condition, const char* label)
{
    printf("%s %s\n", condition ? "PASS" : "FAIL", label);
    failures += !condition;
}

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

static int removeEntry(const char* path, const struct stat* info, int type, struct FTW* position)
{
    (void)info; (void)type; (void)position;
    return remove(path);
}

static void check(const char* root, CFStringRef path, const char* expected, const char* label)
{
    CFURLCacheRef cache = CFURLCacheCreate(kCFAllocatorDefault, 1 << 20, 4 << 20, path);
    CFStringRef directory = _CFURLCacheCopyCacheDirectory(cache);
    char found[1024] = "";
    if (directory) {
        CFStringGetCString(directory, found, sizeof(found), kCFStringEncodingUTF8);
        CFRelease(directory);
    }

    char wanted[1024];
    snprintf(wanted, sizeof(wanted), "%s/%s", root, expected);
    expect(cache && strcmp(found, wanted) == 0, label);
    if (cache) {
        CFRelease(cache);
    }
}

static void storeWithoutDirectory(void)
{
    CFURLCacheRef cache = CFURLCacheCreate(kCFAllocatorDefault, 1 << 20, 4 << 20, NULL);
    CFURLRef url = CFURLCreateWithString(kCFAllocatorDefault, CFSTR("http://example.org/"), NULL);
    CFURLRequestRef request = CFURLRequestCreate(kCFAllocatorDefault, url, 0, 60);
    CFURLResponseRef response = CFURLResponseCreate(kCFAllocatorDefault, url, CFSTR("text/plain"), 4, NULL);
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, (const UInt8*)"body", 4);
    CFCachedURLResponseRef cached = CFCachedURLResponseCreate(kCFAllocatorDefault, response, data, NULL, 0 /* allowed */);

    expect(cache && CFURLCacheAddCachedResponseForRequest(cache, cached, request),
           "a cache without a directory stores a response");
    CFCachedURLResponseRef found = cache ? CFURLCacheCopyResponseForRequest(cache, request) : NULL;
    expect(found != NULL, "the stored response is found in memory");
    if (found) {
        CFRelease(found);
    }
}

int main(void)
{
    char rootTemplate[] = "/tmp/cfurlcache-root.XXXXXX";
    char workTemplate[] = "/tmp/cfurlcache-work.XXXXXX";
    char* root = mkdtemp(rootTemplate);
    char* work = mkdtemp(workTemplate);
    setenv("CACHEDIR", root, 1);
    chdir(work);

    check(root, CFSTR(""), "NSURLCache", "an empty path uses the default directory");
    check(root, CFSTR("Responses"), "NSURLCache/Responses", "a relative path lives under the default directory");
    unsetenv("CACHEDIR");
    storeWithoutDirectory();
    expect(isEmpty(work), "nothing is written to the working directory");

    nftw(root, removeEntry, 8, FTW_DEPTH | FTW_PHYS);
    nftw(work, removeEntry, 8, FTW_DEPTH | FTW_PHYS);
    return failures ? 1 : 0;
}
