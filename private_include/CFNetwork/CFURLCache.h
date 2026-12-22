#ifndef __CFURLCACHE__
#define __CFURLCACHE__

#include "CFCachedURLResponse.h"
#include "CFURLRequest.h"
#include "CFURLResponse.h"

CF_EXTERN_C_BEGIN

typedef struct _CFURLCache* CFURLCacheRef;

CF_EXPORT
CFTypeID CFURLCacheGetTypeID(void);

CF_EXPORT
void CFURLCacheSetShared(CFURLCacheRef cache);

CF_EXPORT
Boolean CFURLCacheGetShared(CFURLCacheRef* cache); // CFRelease() cache

// The capacities of the cache a process has before it sets one.
#define kCFURLCacheDefaultMemoryCapacity 512000
#define kCFURLCacheDefaultDiskCapacity 10000000

// The shared cache (CFURLCacheGetShared), made with the default capacities if
// the process has not set one.
CF_EXPORT CFURLCacheRef CFURLCacheCopySharedURLCache(void);

// The directory the cache keeps its responses in; NULL if it keeps them in memory only.
CF_EXPORT CFStringRef _CFURLCacheCopyCacheDirectory(CFURLCacheRef cache);

CFURLCacheRef CFURLCacheCreate(CFAllocatorRef allocator,
                               size_t memoryCapacity, size_t diskCapacity,
                               CFStringRef path);

CF_EXPORT
size_t CFURLCacheMemoryCapacity(CFURLCacheRef cache);

CF_EXPORT
size_t _CFURLCacheMemoryCapacity(CFURLCacheRef cache);

CF_EXPORT
void CFURLCacheSetMemoryCapacity(CFURLCacheRef cache, size_t capacity);

CF_EXPORT
void _CFURLCacheSetMemoryCapacity(CFURLCacheRef cache, size_t capacity);

CF_EXPORT
size_t CFURLCacheCurrentMemoryUsage(CFURLCacheRef cache);

CF_EXPORT
size_t _CFURLCacheCurrentMemoryUsage(CFURLCacheRef cache);

CF_EXPORT
size_t CFURLCacheDiskCapacity(CFURLCacheRef cache);

CF_EXPORT
size_t _CFURLCacheDiskCapacity(CFURLCacheRef cache);

CF_EXPORT
void CFURLCacheSetDiskCapacity(CFURLCacheRef cache, size_t capacity);

CF_EXPORT
void _CFURLCacheSetDiskCapacity(CFURLCacheRef cache, size_t capacity);

CF_EXPORT
size_t CFURLCacheCurrentDiskUsage(CFURLCacheRef cache);

CF_EXPORT
size_t _CFURLCacheCurrentDiskUsage(CFURLCacheRef cache);

CF_EXPORT
CFCachedURLResponseRef CFURLCacheCopyResponseForRequest(CFURLCacheRef cache,
                                                        CFURLRequestRef request);
CF_EXPORT
CFCachedURLResponseRef _CFURLCacheCopyResponseForRequest(CFURLCacheRef cache,
                                                         CFURLRequestRef request);

CF_EXPORT
Boolean CFURLCacheAddCachedResponseForRequest(CFURLCacheRef cache,
                                              CFCachedURLResponseRef cachedResponse,
                                              CFURLRequestRef request);
CF_EXPORT
Boolean _CFURLCacheAddCachedResponseForRequest(CFURLCacheRef cache,
                                               CFCachedURLResponseRef cachedResponse,
                                               CFURLRequestRef request);

CF_EXPORT
void CFURLCacheRemoveCachedResponseForRequest(CFURLCacheRef cache,
                                              CFURLRequestRef request);

CF_EXPORT
void _CFURLCacheRemoveCachedResponseForRequest(CFURLCacheRef cache,
                                               CFURLRequestRef request);

CF_EXPORT
void CFURLCacheRemoveAllCachedResponses(CFURLCacheRef cache);

CF_EXPORT
void _CFURLCacheRemoveAllCachedResponses(CFURLCacheRef cache);

// Removes the responses stored later than date, in memory and on disk.
// GUESS: the documented "dates later" means the time the response was stored.
CF_EXPORT
void _CFURLCacheRemoveCachedResponsesSinceDate(CFURLCacheRef cache, CFAbsoluteTime date);

CF_EXPORT
void _CFURLCacheSetNSCache(CFURLCacheRef cache, void *nsCache);

CF_EXTERN_C_END

#endif // __CFURLCACHE__
