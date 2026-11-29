// guest test: a cache created with a relative or empty path
// keeps its files under $CACHEDIR/NSURLCache, not in the working directory.
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct _CFURLCache* CFURLCacheRef;
extern CFURLCacheRef CFURLCacheCreate(CFAllocatorRef, size_t, size_t, CFStringRef);
extern CFStringRef _CFURLCacheCopyCacheDirectory(CFURLCacheRef);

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
    expect(isEmpty(work), "nothing is written to the working directory");

    char command[256];
    snprintf(command, sizeof(command), "rm -rf '%s' '%s'", root, work);
    system(command);
    return failures ? 1 : 0;
}
