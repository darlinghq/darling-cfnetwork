//
//  CFURLConnection.c
//  CFNetwork
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#include "CFURLConnection.h"
#include "CFURLStorageSessionInternal.h"
#include "CFURLResponseInternal.h"
#include <CFNetwork/CFSocketStream.h>
#include <CFNetwork/CFHTTPMessage.h>
#include <CFNetwork/CFHTTPStream.h>
#include <CFNetwork/CFProxySupport.h>
#include <CFNetwork/CFCachedURLResponse.h>
#include <CFNetwork/CFURLCache.h>
#include "CFURLResponse.h"
#include <CFNetwork/CFNetworkErrors.h>
#include <stdlib.h>
#include <libkern/OSAtomic.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFNumber.h>
#include <CFNetwork/CFHTTPAuthentication.h>
#include <Security/SecureTransport.h>
#include "CFRuntime.h"
#include <zlib.h>
#include <pthread.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "CFHTTPCookieStorage.h"

// A connection property: a CFBoolean, whether the loader may sniff the MIME
// type of the content. Darling's own string; the loader does not sniff.
const CFStringRef _kCFURLConnectionPropertyShouldSniff = CFSTR("_kCFURLConnectionPropertyShouldSniff");
#include "CFRuntimeUtils.h"

// https://devforums.apple.com/message/108292#108292
#define CFURLREQUEST_MIN_TIMEOUT 240.0

static const CFStringRef ErrorDomain = CFSTR("NSURLErrorDomain");

static const CFIndex kCFURLConnectionRedirectRetryMax = 10;

#define RUNLOOP_WAIT        0.25
#define NUM_QUEUES          16

// Timeout between readStreamEvent gets notified on certain stream.
#define SCHEDULE_EVENT_TIMEOUT 10.0

typedef struct {
    void *pool_context;
} cfurlconnection_runloop_info;

static pthread_mutex_t managerLock = PTHREAD_MUTEX_INITIALIZER;
static CFRunLoopSourceRef managerSource = NULL;
static pthread_cond_t managerCondition = PTHREAD_COND_INITIALIZER;
static OSSpinLock queue_lock = OS_SPINLOCK_INIT;
static CFURLConnectionRef activeConnections[NUM_QUEUES] = { NULL };
static cfurlconnection_runloop_info s_runLoopInfo;
static CFMutableArrayRef enqueuedConnections = NULL;
static CFRunLoopRef managerLoop = NULL;
static int s_managerLoopWokeUp;

static void *CFURLConnectionManager(void *ctx);
static void readStreamEvent(CFReadStreamRef stream, CFStreamEventType type, void *clientCallBackInfo);
static void setProxy(CFReadStreamRef stream);
static void unscheduleFromRunLoops(struct _CFURLConnection *connection);
static void broadcastConnectionState(struct _CFURLConnection *connection, Boolean invalidateConnection);

extern void *_objc_autoreleasePoolPush(void);
extern void _objc_autoreleasePoolPop(void *);

typedef enum {
    kCachingStateNotCaching,
    kCachingStateCaching,
    kCachingStateReplayingCached
} CachingState;

static void startCaching(struct _CFURLConnection *connection);
static void cacheData(struct _CFURLConnection *connection, CFDataRef data);
static void finishCaching(struct _CFURLConnection *connection);
static Boolean replayCached(struct _CFURLConnection *connection);

enum {
    kConnectionEventFinishedBit = 0x100,
    kConnectionEventInvalid     = 0,
    kConnectionEventGotResponse = 1,
    kConnectionEventGotData     = 2,
    kConnectionEventFailed      = 3 | kConnectionEventFinishedBit,
    kConnectionEventFinished    = 4 | kConnectionEventFinishedBit
};
typedef CFIndex ConnectionEventType;

typedef struct {
    CFRuntimeBase _base;
    ConnectionEventType type;
    CFTypeRef payload;
} ConnectionEvent;

static void connectionEventDeallocate(CFTypeRef cf) {
    ConnectionEvent *event = (ConnectionEvent *)cf;
    if (event->payload) {
        CFRelease(event->payload);
    }
}

static const CFRuntimeClass connectionEventClass = {
    .version = 0,
    .className = "CFURLConnectionEvent",
    .finalize = &connectionEventDeallocate
};
static CFTypeID connectionEventTypeID = _kCFRuntimeNotATypeID;

static ConnectionEvent *connectionEventAllocate(ConnectionEventType type, CFTypeRef payload) {
    _CFRuntimeRegisterClassOnce(&connectionEventTypeID, &connectionEventClass);
    CFIndex size = sizeof(ConnectionEvent) - sizeof(CFRuntimeBase);
    ConnectionEvent *event = (ConnectionEvent *)_CFRuntimeCreateInstance(
        kCFAllocatorDefault,
        connectionEventTypeID,
        size,
        NULL);
    event->type = type;
    if (payload) {
        event->payload = CFRetain(payload);
    }
    return event;
}

typedef enum {
    kContentEncodingUnknown,
    kContentEncodingNone,
    kContentEncodingGZIP,
    kContentEncodingDeflate,
} ContentEncoding;

static ContentEncoding parseContentEncoding(CFURLResponseRef response);

struct _CFURLConnection {
    CFRuntimeBase _base;
    CFURLConnectionContext context;
    CFURLConnectionHandlerContext handler;

    Boolean valid;
    Boolean streamValid;
    Boolean finished;

    // A file: URL is read from the file system; there is no HTTP message then.
    Boolean isFile;
    // A data: URL holds its content itself; there is neither an HTTP message nor a stream then.
    Boolean isData;
    // Owned: openConnection() sets the Cookie header on it after the stream has been made from it.
    CFHTTPMessageRef message;
    CFURLRequestRef request;
    // The Cookie header of the request is the store's, added by openConnection().
    Boolean addedStoreCookie;
    CFIndex redirectCycleCount;
    CFReadStreamRef stream;
    CFReadStreamRef replacementStream;
    CFURLResponseRef response;
    CFErrorRef error;
    ContentEncoding contentEncoding;

    CachingState cachingState;
    CFMutableArrayRef cachedDataArray;

    OSSpinLock eventsLock;
    CFMutableArrayRef events;
    // Set while the client defers callbacks: the events stay queued until it stops.
    volatile Boolean defersCallbacks;

    pthread_mutex_t modeLock;
    CFRunLoopRef runLoop;
    CFRunLoopSourceRef source;
    CFMutableArrayRef modes;

    z_stream *zStream;
    // How much of the response body the stream delivered, before any decoding.
    long long bodyReceived;
    CFAbsoluteTime lastScheduleTime;
    CFAbsoluteTime createdTime;
};

static void queueConnectionEvent(struct _CFURLConnection *connection,
                                 ConnectionEventType type, CFTypeRef payload);

static void __CFURLConnectionDeallocate(CFTypeRef cf) {
    struct _CFURLConnection *connection = (struct _CFURLConnection *)cf;
    if (connection->context.info != NULL) {
        connection->context.release(connection->context.info);
        connection->context.info = NULL;
    }

    if (connection->request != NULL) {
        CFRelease(connection->request);
        connection->request = NULL;
    }

    if (connection->message != NULL) {
        CFRelease(connection->message);
        connection->message = NULL;
    }

    if (connection->stream != NULL) {
        CFRelease(connection->stream);
        connection->stream = NULL;
    }

    if (connection->replacementStream != NULL) {
        CFRelease(connection->replacementStream);
        connection->replacementStream = NULL;
    }

    if (connection->handler.info != NULL) {
        connection->handler.release(connection->handler.info);
        connection->handler.info = NULL;
    }

    if (connection->response != NULL) {
        CFRelease(connection->response);
        connection->response = NULL;
    }

    if (connection->error != NULL) {
        CFRelease(connection->error);
        connection->error = NULL;
    }

    if (connection->events != NULL) {
        CFRelease(connection->events);
        connection->events = NULL;
    }

    if (connection->cachedDataArray != NULL) {
        CFRelease(connection->cachedDataArray);
        connection->cachedDataArray = NULL;
    }

    if (connection->zStream != NULL) {
        inflateEnd(connection->zStream);
        free(connection->zStream);
        connection->zStream = NULL;
    }

    if (connection->runLoop != NULL) {
        CFRelease(connection->runLoop);
        connection->runLoop = NULL;
    }

    if (connection->modes != NULL) {
        CFRelease(connection->modes);
        connection->modes = NULL;
    }
}

static CFTypeID __kCFURLConnectionTypeID = _kCFRuntimeNotATypeID;

static const CFRuntimeClass __CFURLConnectionClass = {
    _kCFRuntimeScannedObject,
    "CFURLConnection",
    NULL,
    NULL,
    __CFURLConnectionDeallocate,
    NULL,
    NULL,
    NULL,
    NULL
};

static void __CFURLConnectionInitialize(void) {
    __kCFURLConnectionTypeID = _CFRuntimeRegisterClass(&__CFURLConnectionClass);
}

CFTypeID CFURLConnectionGetTypeID(void) {
    if (__kCFURLConnectionTypeID == _kCFRuntimeNotATypeID) {
        __CFURLConnectionInitialize();
    }
    return __kCFURLConnectionTypeID;
}

const CFStringRef _kCFURLConnectionPrivateRunLoopMode = CFSTR("URLConnectionMode");

static const void *noopRetain(const void *info) {
    return info;
}

static void noopRelease(const void *info) {

}

CF_RETURNS_RETAINED static CFStringRef pointerDescription(const void *info) {
    return CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%p"), info);
}

static Boolean pointerEqual(const void *info1, const void *info2) {
    return info1 == info2;
}

static CFHashCode pointerHash(const void *info) {
    return (CFHashCode)info;
}

static Boolean noopHandledByProtocol(const void *info)
{
    return false;
}

static Boolean noopCanAuth(const void *info, CFURLProtectionSpaceRef space)
{
    return true;
}

static void noopCancel(const void *info, CFURLAuthChallengeRef challenge)
{

}

static void noopFailure(const void *info, CFErrorRef error) {

}

static void noopReceive(const void *info, CFURLAuthChallengeRef challenge)
{

}

static void noopSend(const void *info, CFURLAuthChallengeRef challenge)
{

}
static void noopAuth(const void *info, CFURLAuthChallengeRef challenge) {

}

static Boolean noopCredentialStorage(const void *info) {
    return true;
}

static void connectionGotResponse(struct _CFURLConnection *connection, CFURLResponseRef response);
static void connectionFailed(struct _CFURLConnection *connection, CFErrorRef error);
static void connectionGotData(struct _CFURLConnection *connection, CFDataRef data);
static void connectionFinished(struct _CFURLConnection *connection);

static Boolean hasScheme(CFURLRef url, CFStringRef expected) {
    CFStringRef scheme = url ? CFURLCopyScheme(url) : NULL;
    if (scheme == NULL) {
        return false;
    }
    Boolean matches = CFStringCompare(scheme, expected, kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    CFRelease(scheme);
    return matches;
}

// The MIME types of the file name extensions macOS 26.7.3 reports for files loaded through NSURLConnection.
static const struct {
    const char *extension;
    const char *mimeType;
} fileExtensionTypes[] = {
    { "aac", "audio/aac" }, { "aif", "audio/aiff" }, { "aiff", "audio/aiff" }, { "avi", "video/avi" },
    { "avif", "image/avif" }, { "bmp", "image/bmp" }, { "css", "text/css" }, { "csv", "text/csv" },
    { "dmg", "application/x-apple-diskimage" }, { "doc", "application/msword" },
    { "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document" },
    { "flac", "audio/flac" }, { "gif", "image/gif" }, { "gz", "application/x-gzip" }, { "heic", "image/heic" },
    { "htm", "text/html" }, { "html", "text/html" }, { "ico", "image/vnd.microsoft.icon" }, { "ics", "text/calendar" },
    { "jar", "application/java-archive" }, { "jpe", "image/jpeg" }, { "jpeg", "image/jpeg" }, { "jpg", "image/jpeg" },
    { "js", "text/javascript" }, { "json", "application/json" }, { "m4a", "audio/x-m4a" }, { "m4v", "video/x-m4v" },
    { "markdown", "text/markdown" }, { "md", "text/markdown" }, { "mjs", "text/javascript" }, { "mov", "video/quicktime" },
    { "mp3", "audio/mpeg" }, { "mp4", "video/mp4" }, { "mpeg", "video/mpeg" }, { "mpg", "video/mpeg" },
    { "oga", "audio/ogg" }, { "ogg", "audio/ogg" }, { "otf", "font/otf" }, { "pdf", "application/pdf" },
    { "png", "image/png" }, { "rss", "application/rss+xml" }, { "rtf", "text/rtf" }, { "shtml", "text/html" },
    { "svg", "image/svg+xml" }, { "svgz", "image/svg+xml" }, { "tar", "application/x-tar" },
    { "text", "text/plain" }, { "tif", "image/tiff" }, { "tiff", "image/tiff" },
    { "tsv", "text/tab-separated-values" }, { "ttf", "font/ttf" }, { "txt", "text/plain" }, { "vcf", "text/vcard" },
    { "vtt", "text/vtt" }, { "wav", "audio/vnd.wave" }, { "webm", "video/webm" }, { "webp", "image/webp" },
    { "xht", "application/xhtml+xml" }, { "xhtml", "application/xhtml+xml" }, { "xls", "application/vnd.ms-excel" },
    { "xml", "application/xml" }, { "zip", "application/zip" },
};

static CFStringRef copyMIMETypeForExtension(CFURLRef url) {
    CFStringRef extension = CFURLCopyPathExtension(url);
    if (extension == NULL) {
        return NULL;
    }
    char name[16];
    Boolean converted = CFStringGetCString(extension, name, sizeof(name), kCFStringEncodingUTF8);
    CFRelease(extension);
    if (!converted) {
        return NULL;
    }
    for (size_t idx = 0; idx < sizeof(fileExtensionTypes) / sizeof(fileExtensionTypes[0]); idx++) {
        if (strcasecmp(name, fileExtensionTypes[idx].extension) == 0) {
            return CFStringCreateWithCString(kCFAllocatorDefault, fileExtensionTypes[idx].mimeType, kCFStringEncodingUTF8);
        }
    }
    return NULL;
}

// Whether BYTES start with PATTERN, comparing ASCII letters case-insensitively.
static Boolean startsWithCaseless(const UInt8 *bytes, size_t length, const char *pattern) {
    size_t patternLength = strlen(pattern);
    return length >= patternLength && strncasecmp((const char *)bytes, pattern, patternLength) == 0;
}

static Boolean startsWith(const UInt8 *bytes, size_t length, const char *pattern, size_t patternLength) {
    return length >= patternLength && memcmp(bytes, pattern, patternLength) == 0;
}

// The type of content whose file name says nothing, following the rules for identifying an unknown MIME type of the
// WHATWG MIME Sniffing standard (https://mimesniff.spec.whatwg.org/): HTML and XML by their leading markup, a few
// formats by their signatures, then text unless a byte only binary data has; empty content is text.
static CFStringRef copySniffedMIMEType(const UInt8 *bytes, size_t length) {
    static const char *const htmlTags[] = {
        "<!DOCTYPE HTML", "<HTML", "<HEAD", "<SCRIPT", "<IFRAME", "<H1", "<DIV", "<FONT", "<TABLE", "<A", "<STYLE",
        "<TITLE", "<B", "<BODY", "<BR", "<P", "<!--",
    };
    size_t start = 0;
    while (start < length && (bytes[start] == '\t' || bytes[start] == '\n' || bytes[start] == '\f' ||
                              bytes[start] == '\r' || bytes[start] == ' ')) {
        start++;
    }
    const UInt8 *markup = bytes + start;
    size_t markupLength = length - start;
    for (size_t idx = 0; idx < sizeof(htmlTags) / sizeof(htmlTags[0]); idx++) {
        size_t tagLength = strlen(htmlTags[idx]);
        // a tag name ends with a space or a ">"
        if (startsWithCaseless(markup, markupLength, htmlTags[idx]) && markupLength > tagLength &&
            (markup[tagLength] == ' ' || markup[tagLength] == '>')) {
            return CFSTR("text/html");
        }
    }
    if (startsWith(markup, markupLength, "<?xml", 5)) {
        return CFSTR("text/xml");
    }
    if (startsWith(bytes, length, "%PDF-", 5)) {
        return CFSTR("application/pdf");
    }
    if (startsWith(bytes, length, "\x89PNG\r\n\x1a\n", 8)) {
        return CFSTR("image/png");
    }
    if (startsWith(bytes, length, "GIF87a", 6) || startsWith(bytes, length, "GIF89a", 6)) {
        return CFSTR("image/gif");
    }
    if (startsWith(bytes, length, "\xff\xd8\xff", 3)) {
        return CFSTR("image/jpeg");
    }
    if (startsWith(bytes, length, "\xfe\xff", 2) || startsWith(bytes, length, "\xff\xfe", 2) ||
        startsWith(bytes, length, "\xef\xbb\xbf", 3)) {
        return CFSTR("text/plain");
    }
    for (size_t idx = 0; idx < length; idx++) {
        UInt8 byte = bytes[idx];
        if (byte <= 0x08 || byte == 0x0b || (byte >= 0x0e && byte <= 0x1a) || (byte >= 0x1c && byte <= 0x1f)) {
            return CFSTR("application/octet-stream");
        }
    }
    return CFSTR("text/plain");
}

static void failConnection(struct _CFURLConnection *connection, CFIndex code) {
    CFErrorRef error = CFErrorCreate(kCFAllocatorDefault, ErrorDomain, code, NULL);
    connectionFailed(connection, error);
    CFRelease(error);
}

static CFIndex fileErrorCode(int error) {
    return error == EACCES || error == EPERM ? kCFURLErrorNoPermissionsToReadFile : kCFURLErrorFileDoesNotExist;
}

// A file: URL gets a plain URL response, made before the file is read: its MIME type is that of the file name
// extension, else what the start of the file looks like; its expected length is the file's size, unknown (-1) for
// an empty file; it has no text encoding name. A missing file and a directory fail the load.
static void openFileConnection(struct _CFURLConnection *connection) {
    CFURLRef url = CFURLRequestGetURL(connection->request);
    char path[PATH_MAX];
    struct stat info;
    if (!CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
        failConnection(connection, kCFURLErrorFileDoesNotExist);
        return;
    }
    if (stat(path, &info) != 0) {
        failConnection(connection, fileErrorCode(errno));
        return;
    }
    if (S_ISDIR(info.st_mode)) {
        failConnection(connection, kCFURLErrorFileIsDirectory);
        return;
    }

    CFStringRef mimeType = copyMIMETypeForExtension(url);
    if (mimeType == NULL) {
        int fd = open(path, O_RDONLY);
        if (fd < 0) {
            failConnection(connection, fileErrorCode(errno));
            return;
        }
        UInt8 head[512];
        ssize_t length = read(fd, head, sizeof(head));
        close(fd);
        mimeType = copySniffedMIMEType(head, length > 0 ? (size_t)length : 0);
    }
    CFURLResponseRef response = CFURLResponseCreate(kCFAllocatorDefault, url, mimeType,
                                                    info.st_size > 0 ? (int64_t)info.st_size : -1, NULL);
    CFRelease(mimeType);
    connectionGotResponse(connection, response);
    CFRelease(response);

    connection->streamValid = true;
    connection->lastScheduleTime = CFAbsoluteTimeGetCurrent();
    CFReadStreamScheduleWithRunLoop(connection->stream, CFRunLoopGetCurrent(), kCFRunLoopCommonModes);
    CFReadStreamOpen(connection->stream);
}

// data: URLs (RFC 2397): data:[<media type>][;base64],<data>
//
// QUIRK: where RFC 2397 says otherwise or says nothing, the URL is read as macOS reads it:
// - no charset parameter gives no text encoding name, not US-ASCII; a media type without "/" is text/plain;
//   the type and the charset are reported in lower case, the type and the charset value without surrounding spaces;
// - the header is percent-decoded as a whole before it is split at ";"; a parameter that begins with "base64"
//   means base64, one that contains "charset=" names the encoding, and the first such one counts;
// - base64 data may contain white space; otherwise it is groups of four characters, each of which may be padded;
// - a URL whose part after "data:" begins with "/" or has no "," fails with error -10 of
//   kCFErrorDomainCFNetwork; the request method is ignored.
// Evidence: black-box observation of NSURLConnection and NSURLSession on macOS 10.14.4 and 26.7.3 (x86_64),
// the same results on both (tier 2). Test: tests/data-url.m
#define DATA_URL_ERROR_CODE (-10)

static int hexValue(UInt8 c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int base64Value(UInt8 c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static CFDataRef createPercentDecodedData(const UInt8 *text, CFIndex length) {
    CFMutableDataRef decoded = CFDataCreateMutable(kCFAllocatorDefault, 0);
    for (CFIndex idx = 0; idx < length; idx++) {
        UInt8 byte = text[idx];
        if (byte == '%' && length - idx > 2 && hexValue(text[idx + 1]) >= 0 && hexValue(text[idx + 2]) >= 0) {
            byte = (UInt8)(hexValue(text[idx + 1]) << 4 | hexValue(text[idx + 2]));
            idx += 2;
        }
        CFDataAppendBytes(decoded, &byte, 1);
    }
    return decoded;
}

// NULL if TEXT is not base64
static CFDataRef createBase64DecodedData(const UInt8 *text, CFIndex length) {
    CFMutableDataRef decoded = CFDataCreateMutable(kCFAllocatorDefault, 0);
    UInt8 group[4];
    int count = 0;
    for (CFIndex idx = 0; idx < length; idx++) {
        UInt8 c = text[idx];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\f' || c == '\r') {
            continue;
        }
        group[count++] = c;
        if (count < 4) {
            continue;
        }
        count = 0;
        int padding = group[3] != '=' ? 0 : group[2] != '=' ? 1 : 2;
        UInt32 bits = 0;
        for (int i = 0; i < 4 - padding; i++) {
            int value = base64Value(group[i]);
            if (value < 0) {
                CFRelease(decoded);
                return NULL;
            }
            bits |= (UInt32)value << (18 - 6 * i);
        }
        UInt8 bytes[3] = { (UInt8)(bits >> 16), (UInt8)(bits >> 8), (UInt8)bits };
        CFDataAppendBytes(decoded, bytes, 3 - padding);
    }
    if (count != 0) {
        CFRelease(decoded);
        return NULL;
    }
    return decoded;
}

// What the media type and parameters before the "," of a data: URL say
static void parseDataURLHeader(const UInt8 *bytes, CFIndex length, CFStringRef *mimeType, CFStringRef *encodingName,
                               Boolean *isBase64) {
    CFStringRef escaped = CFStringCreateWithBytes(kCFAllocatorDefault, bytes, length, kCFStringEncodingUTF8, false);
    CFStringRef header = escaped ? CFURLCreateStringByReplacingPercentEscapes(kCFAllocatorDefault, escaped, CFSTR("")) : NULL;
    if (header == NULL) {
        // the escapes are not UTF-8
        header = escaped ? (CFStringRef)CFRetain(escaped) : (CFStringRef)CFRetain(CFSTR(""));
    }
    CFArrayRef parts = CFStringCreateArrayBySeparatingStrings(kCFAllocatorDefault, header, CFSTR(";"));

    *mimeType = NULL;
    *encodingName = NULL;
    *isBase64 = false;
    for (CFIndex idx = 0; idx < CFArrayGetCount(parts); idx++) {
        CFStringRef part = (CFStringRef)CFArrayGetValueAtIndex(parts, idx);
        CFRange whole = CFRangeMake(0, CFStringGetLength(part));
        CFRange found;
        if (idx == 0) {
            if (CFStringFindWithOptions(part, CFSTR("/"), whole, 0, &found)) {
                CFMutableStringRef type = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, part);
                CFStringTrimWhitespace(type);
                CFStringLowercase(type, NULL);
                *mimeType = type;
            }
        } else if (CFStringFindWithOptions(part, CFSTR("base64"), whole, kCFCompareAnchored | kCFCompareCaseInsensitive, &found)) {
            *isBase64 = true;
        } else if (*encodingName == NULL &&
                   CFStringFindWithOptions(part, CFSTR("charset="), whole, kCFCompareCaseInsensitive, &found)) {
            CFIndex start = found.location + found.length;
            CFStringRef value = CFStringCreateWithSubstring(kCFAllocatorDefault, part,
                                                            CFRangeMake(start, whole.length - start));
            CFMutableStringRef name = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, value);
            CFRelease(value);
            CFStringTrimWhitespace(name);
            CFStringLowercase(name, NULL);
            *encodingName = name;
        }
    }
    if (*mimeType == NULL) {
        *mimeType = (CFStringRef)CFRetain(CFSTR("text/plain"));
    }
    if (*encodingName != NULL && CFStringGetLength(*encodingName) == 0) {
        CFRelease(*encodingName);
        *encodingName = NULL;
    }
    CFRelease(parts);
    CFRelease(header);
    if (escaped != NULL) {
        CFRelease(escaped);
    }
}

// The whole load: there is nothing to wait for, so the response, the data and the end are queued at once
static void openDataConnection(struct _CFURLConnection *connection) {
    CFURLRef url = CFURLRequestGetURL(connection->request);
    CFURLRef absolute = CFURLCopyAbsoluteURL(url);
    CFDataRef text = CFStringCreateExternalRepresentation(kCFAllocatorDefault, CFURLGetString(absolute),
                                                          kCFStringEncodingUTF8, 0);
    CFRelease(absolute);

    const UInt8 *bytes = text ? CFDataGetBytePtr(text) : NULL;
    CFIndex length = text ? CFDataGetLength(text) : 0;
    const UInt8 *colon = length ? memchr(bytes, ':', length) : NULL;
    const UInt8 *spec = colon ? colon + 1 : NULL;
    CFIndex specLength = spec ? bytes + length - spec : 0;
    const UInt8 *comma = specLength && spec[0] != '/' ? memchr(spec, ',', specLength) : NULL;

    CFStringRef mimeType = NULL, encodingName = NULL;
    CFDataRef body = NULL;
    if (comma != NULL) {
        Boolean isBase64;
        parseDataURLHeader(spec, comma - spec, &mimeType, &encodingName, &isBase64);
        body = createPercentDecodedData(comma + 1, spec + specLength - (comma + 1));
        if (isBase64) {
            CFDataRef decoded = createBase64DecodedData(CFDataGetBytePtr(body), CFDataGetLength(body));
            CFRelease(body);
            body = decoded;
        }
    }

    if (body == NULL) {
        CFErrorRef error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainCFNetwork, DATA_URL_ERROR_CODE, NULL);
        connectionFailed(connection, error);
        CFRelease(error);
    } else {
        CFURLResponseRef response = CFURLResponseCreate(kCFAllocatorDefault, url, mimeType, CFDataGetLength(body),
                                                        encodingName);
        connectionGotResponse(connection, response);
        CFRelease(response);
        if (CFDataGetLength(body) > 0) {
            connectionGotData(connection, body);
        }
        connectionFinished(connection);
        CFRelease(body);
    }

    if (mimeType != NULL) {
        CFRelease(mimeType);
    }
    if (encodingName != NULL) {
        CFRelease(encodingName);
    }
    if (text != NULL) {
        CFRelease(text);
    }
}

static void openConnection(struct _CFURLConnection * connection) {
    if (connection->isData) {
        openDataConnection(connection);
        return;
    }
    if (connection->isFile) {
        openFileConnection(connection);
        return;
    }
    if (replayCached(connection)) {
        return;
    }
    CFDictionaryRef cookiesHeaderFields = NULL;
    // Documented for -[NSMutableURLRequest setHTTPShouldHandleCookies:]: a Cookie header set on the request overrides
    // the cookies of the store.
    if (CFURLRequestShouldHandleCookes(connection->request) &&
        CFURLRequestFirstFieldIndex(connection->request, CFSTR("Cookie"), 0) == kCFNotFound) {
        CFHTTPCookieStorageRef cookieStorage = __CFURLStorageSessionCopyCookieStorageOrDefault(__CFURLRequestGetStorageSession(connection->request));
        cookiesHeaderFields = CFHTTPCookieStorageCopyRequestHeaderFieldsForURL(cookieStorage, CFURLRequestGetURL(connection->request));
        CFRelease(cookieStorage);
    }
    if (cookiesHeaderFields != NULL) {
        CFMutableURLRequestRef alteredRequest = CFURLRequestCreateMutableCopy(kCFAllocatorDefault, connection->request);
        CFURLRequestAddValueForHTTPField(alteredRequest, CFSTR("Cookie"), CFDictionaryGetValue(cookiesHeaderFields, CFSTR("Cookie")));
        CFRelease(connection->request);
        connection->request = alteredRequest;
        connection->addedStoreCookie = true;
        CFHTTPMessageSetHeaderFieldValue(connection->message, CFSTR("Cookie"), CFDictionaryGetValue(cookiesHeaderFields, CFSTR("Cookie")));
        CFRelease(cookiesHeaderFields);
    }

    connection->streamValid = true;
    connection->lastScheduleTime = CFAbsoluteTimeGetCurrent();
    CFReadStreamScheduleWithRunLoop(connection->stream, CFRunLoopGetCurrent(), kCFRunLoopCommonModes);
    CFReadStreamOpen(connection->stream);
    __CFURLRequestLog(connection->request);
}

static void broadcastConnectionState(struct _CFURLConnection *connection, Boolean invalidateConnection) {
    OSSpinLockLock(&queue_lock);
    connection->streamValid = false;
    if (invalidateConnection) {
        connection->valid = false;
    }
    OSSpinLockUnlock(&queue_lock);
    CFRunLoopSourceSignal(managerSource);
    CFRunLoopWakeUp(managerLoop);
}

// The run loops own the source while it is scheduled, and the client may unschedule it from another thread
// at any time; signal it only through a reference taken while it is still scheduled.
static void signalConnectionSource(struct _CFURLConnection *connection) {
    pthread_mutex_lock(&connection->modeLock);
    CFRunLoopSourceRef source = connection->source ? (CFRunLoopSourceRef)CFRetain(connection->source) : NULL;
    CFRunLoopRef runLoop = connection->runLoop ? (CFRunLoopRef)CFRetain(connection->runLoop) : NULL;
    pthread_mutex_unlock(&connection->modeLock);

    if (source) {
        CFRunLoopSourceSignal(source);
        CFRelease(source);
    }
    if (runLoop) {
        CFRunLoopWakeUp(runLoop);
        CFRelease(runLoop);
    }
}

// Removes the source from RUNLOOPMODE, or from every mode when it is NULL; the source is forgotten once it is
// in no mode, since the run loops held the only references to it. Called with modeLock held; returns a
// reference to the source for the caller to release after unlocking, because the source retains the connection.
static CFRunLoopSourceRef removeSourceLocked(struct _CFURLConnection *connection, CFRunLoopRef runLoop,
                                             CFStringRef runLoopMode) {
    if (connection->source == NULL)
        return NULL;

    CFRunLoopSourceRef source = (CFRunLoopSourceRef)CFRetain(connection->source);
    if (runLoopMode == NULL) {
        for (CFIndex idx = 0; idx < CFArrayGetCount(connection->modes); idx++)
            CFRunLoopRemoveSource(runLoop, source, (CFStringRef)CFArrayGetValueAtIndex(connection->modes, idx));
        CFArrayRemoveAllValues(connection->modes);
    } else {
        CFIndex idx = CFArrayGetFirstIndexOfValue(connection->modes, CFRangeMake(0, CFArrayGetCount(connection->modes)), runLoopMode);
        if (idx != kCFNotFound)
            CFArrayRemoveValueAtIndex(connection->modes, idx);
        CFRunLoopRemoveSource(runLoop, source, runLoopMode);
    }
    if (CFArrayGetCount(connection->modes) == 0)
        connection->source = NULL;
    return source;
}

static void queueConnectionEvent(struct _CFURLConnection *connection,
                                 ConnectionEventType type, CFTypeRef payload) {
    assert(!connection->finished);

    // Before the event is queued: the client's thread may deliver it at once and then ask for the
    // connection's response or error.
    switch (type) {
        case kConnectionEventGotResponse: {
            assert(!connection->response);
            connection->response = (CFURLResponseRef)CFRetain(payload);
            connection->contentEncoding = parseContentEncoding(connection->response);
            startCaching(connection);
            break;
        }
        case kConnectionEventGotData: {
            cacheData(connection, (CFDataRef)payload);
            break;
        }
        case kConnectionEventFailed: {
            assert(!connection->error);
            connection->error = (CFErrorRef)CFRetain(payload);
            break;
        }
    }

    OSSpinLockLock(&connection->eventsLock);
    if (!connection->events) {
        connection->events = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    }
    ConnectionEvent *event = connectionEventAllocate(type, payload);
    CFArrayAppendValue(connection->events, event);
    CFRelease(event);
    OSSpinLockUnlock(&connection->eventsLock);

    signalConnectionSource(connection);

    if (type & kConnectionEventFinishedBit) {
        connection->finished = true;
        broadcastConnectionState(connection, true);
    }
}

static ConnectionEvent *dequeueConnectionEvent(struct _CFURLConnection *connection) {
    ConnectionEvent *event = NULL;
    OSSpinLockLock(&connection->eventsLock);
    if (CFArrayGetCount(connection->events)) {
        event = (ConnectionEvent *)CFRetain(CFArrayGetValueAtIndex(connection->events, 0));
        CFArrayRemoveValueAtIndex(connection->events, 0);
    }
    OSSpinLockUnlock(&connection->eventsLock);
    return event;
}

static void connectionGotResponse(struct _CFURLConnection * connection, CFURLResponseRef response) {
    queueConnectionEvent(connection, kConnectionEventGotResponse, response);
}

static void connectionFinished(struct _CFURLConnection *connection) {
    queueConnectionEvent(connection, kConnectionEventFinished, NULL);
}

static void connectionFailed(struct _CFURLConnection *connection, CFErrorRef error) {
    queueConnectionEvent(connection, kConnectionEventFailed, error);
}

static void connectionGotData(struct _CFURLConnection *connection, CFDataRef data) {
    queueConnectionEvent(connection, kConnectionEventGotData, data);
}

static void connectionDecodeData(struct _CFURLConnection *connection, CFDataRef data) {
    if (connection->contentEncoding != kContentEncodingGZIP &&
        connection->contentEncoding != kContentEncodingDeflate)
    {
        CFErrorRef error = CFErrorCreate(kCFAllocatorDefault, ErrorDomain, kCFURLErrorCannotDecodeRawData, nil);
        connectionFailed(connection, error);
        CFRelease(error);
        return;
    }

    int status = Z_OK;
    CFIndex length = CFDataGetLength(data);
    CFIndex halfLength = length / 2;
    CFMutableDataRef outputData = CFDataCreateMutable(kCFAllocatorDefault, 0);
    CFDataIncreaseLength(outputData, length + halfLength);

    /* Inflate with the connection's own stream: its internal state points back at the z_stream it was
     * initialised in, so zlib refuses a copy, and a copy would lose the state needed for the next chunk. */
    z_stream *zStream = connection->zStream;
    zStream->next_in = (Bytef *)CFDataGetMutableBytePtr((CFMutableDataRef)data);
    zStream->avail_in = (unsigned int)length;
    zStream->total_out = 0;
    for (;;) {
        if (zStream->total_out >= CFDataGetLength(outputData)) {
            /* At least one byte: a one-byte chunk has halfLength 0, and inflate() without output space fails. */
            CFDataIncreaseLength(outputData, halfLength > 0 ? halfLength : 1);
        }

        zStream->next_out = (Bytef *)CFDataGetMutableBytePtr(outputData) + zStream->total_out;
        zStream->avail_out = (unsigned int)(CFDataGetLength(outputData) - zStream->total_out);

        status = inflate(zStream, Z_BLOCK);
        if (status == Z_BUF_ERROR && zStream->avail_in == 0) {
            /* Nothing was left to produce: the previous call filled the buffer exactly. */
            status = Z_OK;
            break;
        }
        if (status == Z_STREAM_END || status < 0) {
            break;
        }
        /* Done once the chunk is consumed and the output buffer was not filled: otherwise inflate()
         * may still hold decoded bytes (a long match) that need more output space. */
        if (zStream->avail_in == 0 && zStream->avail_out != 0) {
            break;
        }
    }

    if (status == Z_OK || status == Z_STREAM_END) {
        CFDataSetLength(outputData, zStream->total_out);
        connectionGotData(connection, outputData);
    } else {
        CFErrorRef error = CFErrorCreate(kCFAllocatorDefault, ErrorDomain, kCFURLErrorCannotDecodeRawData, nil);
        connectionFailed(connection, error);
        CFRelease(error);
    }

    CFRelease(outputData);
}

static void checkTimeoutForActiveConnections() {
    struct _CFURLConnection *connection = NULL;
    OSSpinLockLock(&queue_lock);
    for (int i = 0; i < NUM_QUEUES; i++) {
        if (activeConnections[i] != NULL) {
            if (CFAbsoluteTimeGetCurrent() - activeConnections[i]->lastScheduleTime > SCHEDULE_EVENT_TIMEOUT) {
                // The stream gets lost.
                connection = (struct _CFURLConnection *)activeConnections[i];
                break;
            }
        }
    }
    OSSpinLockUnlock(&queue_lock);
    if (connection && !connection->finished) {
        CFErrorRef timeoutError = CFErrorCreate(kCFAllocatorDefault, ErrorDomain, kCFURLErrorTimedOut, nil);
        connectionFailed(connection, timeoutError);
        CFRelease(timeoutError);
    }
}

static SInt32 effectivePort(CFURLRef url, CFStringRef scheme) {
    SInt32 port = CFURLGetPortNumber(url);
    if (port != -1) {
        return port;
    }
    return CFStringCompare(scheme, CFSTR("https"), kCFCompareCaseInsensitive) == kCFCompareEqualTo ? 443 : 80;
}

// Scheme, host and port, as the NSURLSession loader compares them.
static Boolean sameOrigin(CFURLRef a, CFURLRef b) {
    CFStringRef schemeA = CFURLCopyScheme(a);
    CFStringRef schemeB = CFURLCopyScheme(b);
    CFStringRef hostA = CFURLCopyHostName(a);
    CFStringRef hostB = CFURLCopyHostName(b);
    Boolean same = schemeA && schemeB && hostA && hostB &&
        CFStringCompare(schemeA, schemeB, kCFCompareCaseInsensitive) == kCFCompareEqualTo &&
        CFStringCompare(hostA, hostB, kCFCompareCaseInsensitive) == kCFCompareEqualTo &&
        effectivePort(a, schemeA) == effectivePort(b, schemeB);
    if (schemeA) CFRelease(schemeA);
    if (schemeB) CFRelease(schemeB);
    if (hostA) CFRelease(hostA);
    if (hostB) CFRelease(hostB);
    return same;
}

static void removeHeader(CFMutableURLRequestRef request, CFStringRef field) {
    CFIndex index;
    while ((index = CFURLRequestFirstFieldIndex(request, field, 0)) != kCFNotFound) {
        CFURLRequestRemoveHTTPField(request, index);
    }
}

// The request that follows a redirect (RFC 9110 section 15.4). It is a copy, so that the settings of the
// redirected request are kept.
static CFMutableURLRequestRef createRedirectRequest(struct _CFURLConnection *connection, CFURLRef from,
                                                    CFURLRef to, UInt32 statusCode) {
    CFMutableURLRequestRef request = CFURLRequestCreateMutableCopy(kCFAllocatorDefault, connection->request);
    CFURLRequestSetURL(request, to);
    // openConnection() adds the store's cookies for the new URL.
    if (connection->addedStoreCookie) {
        removeHeader(request, CFSTR("Cookie"));
    }
    if (!sameOrigin(from, to)) {
        removeHeader(request, CFSTR("Authorization"));
        removeHeader(request, CFSTR("Proxy-Authorization"));
        removeHeader(request, CFSTR("Cookie"));
        removeHeader(request, CFSTR("Host"));
    }

    CFStringRef method = CFURLRequestCopyHTTPMethod(request);
    Boolean isHead = CFStringCompare(method, CFSTR("HEAD"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    Boolean isPost = CFStringCompare(method, CFSTR("POST"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    CFRelease(method);
    if ((statusCode == 303 && !isHead) || ((statusCode == 301 || statusCode == 302) && isPost)) {
        CFURLRequestSetHTTPMethod(request, CFSTR("GET"));
        CFURLRequestSetHTTPBody(request, NULL);
        CFURLRequestSetHTTPBodyStream(request, NULL);
        removeHeader(request, CFSTR("Content-Encoding"));
        removeHeader(request, CFSTR("Content-Language"));
        removeHeader(request, CFSTR("Content-Length"));
        removeHeader(request, CFSTR("Content-Location"));
        removeHeader(request, CFSTR("Content-Type"));
        removeHeader(request, CFSTR("Digest"));
        removeHeader(request, CFSTR("Last-Modified"));
        removeHeader(request, CFSTR("Transfer-Encoding"));
    }
    return request;
}

typedef enum {
    kRedirectNone,
    kRedirectFollowed,
    // The delegate refused it: the redirect response and its body are the result.
    kRedirectDeclined,
    // Failed, or cancelled by the delegate.
    kRedirectStopped
} RedirectOutcome;

static RedirectOutcome failRedirect(struct _CFURLConnection *connection, CFIndex code) {
    CFErrorRef error = CFErrorCreate(kCFAllocatorDefault, ErrorDomain, code, NULL);
    connectionFailed(connection, error);
    CFRelease(error);
    return kRedirectStopped;
}

static Boolean isHTTPURL(CFURLRef url) {
    CFStringRef scheme = url ? CFURLCopyScheme(url) : NULL;
    if (scheme == NULL) {
        return false;
    }
    Boolean isHTTP = CFStringCompare(scheme, CFSTR("http"), kCFCompareCaseInsensitive) == kCFCompareEqualTo ||
        CFStringCompare(scheme, CFSTR("https"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    CFRelease(scheme);
    return isHTTP;
}

static RedirectOutcome followRedirect(struct _CFURLConnection *connection, CFURLRef finalUrl,
                                      CFURLResponseRef response, UInt32 statusCode) {
    CFStringRef location = (CFStringRef)CFDictionaryGetValue(CFURLResponseGetHeaderFields(response), CFSTR("Location"));
    CFURLRef relative = location ? CFURLCreateWithString(kCFAllocatorDefault, location, finalUrl) : NULL;
    if (relative == NULL) {
        return failRedirect(connection, kCFURLErrorRedirectToNonExistentLocation);
    }
    CFURLRef url = CFURLCopyAbsoluteURL(relative);
    CFRelease(relative);
    CFURLRequestRef next = createRedirectRequest(connection, finalUrl, url, statusCode);
    CFRelease(url);

    // The same URL again is a loop, unless the method changed (a POST answered by a 303 to its own URL).
    CFStringRef oldMethod = CFURLRequestCopyHTTPMethod(connection->request);
    CFStringRef newMethod = CFURLRequestCopyHTTPMethod(next);
    Boolean loop = CFStringCompare(location, CFURLGetString(finalUrl), 0) == kCFCompareEqualTo &&
        CFStringCompare(oldMethod, newMethod, 0) == kCFCompareEqualTo;
    CFRelease(oldMethod);
    CFRelease(newMethod);
    if (loop) {
        CFRelease(next);
        return failRedirect(connection, kCFErrorHTTPRedirectionLoopDetected);
    }
    if (++connection->redirectCycleCount > kCFURLConnectionRedirectRetryMax) {
        CFRelease(next);
        return failRedirect(connection, kCFURLErrorHTTPTooManyRedirects);
    }

    if (connection->handler.redirect != NULL) {
        // the delegate returns the request retained, or NULL to refuse the redirect
        CFURLRequestRef chosen = connection->handler.redirect(connection->handler.info, next, response);
        CFRelease(next);
        next = chosen;
    }
    // CFURLConnectionCancel() may have been called from the delegate.
    if (!connection->valid || next == NULL) {
        if (next != NULL) {
            CFRelease(next);
        }
        return connection->valid ? kRedirectDeclined : kRedirectStopped;
    }
    // A body stream is not serialized (see CFHTTPMessageCreateRequestFromURLRequest), and one that was read
    // cannot be read again: fail rather than send the request without its body.
    if (CFURLRequestGetHTTPBodyStream(next) != NULL) {
        CFRelease(next);
        return failRedirect(connection, kCFURLErrorRequestBodyStreamExhausted);
    }

    // The delegate may have chosen any URL.
    if (!isHTTPURL(CFURLRequestGetURL(next))) {
        CFRelease(next);
        return failRedirect(connection, kCFURLErrorUnsupportedURL);
    }

    CFHTTPMessageRef message = CFHTTPMessageCreateRequestFromURLRequest(kCFAllocatorDefault, next);
    CFReadStreamRef stream = message ? CFReadStreamCreateForHTTPRequest(kCFAllocatorDefault, message) : NULL;
    if (stream == NULL) {
        if (message != NULL) {
            CFRelease(message);
        }
        CFRelease(next);
        return failRedirect(connection, kCFURLErrorUnsupportedURL);
    }

    CFRelease(connection->request);
    connection->request = next;
    connection->addedStoreCookie = false;
    CFRelease(connection->message);
    connection->message = message;
    connection->replacementStream = stream;
    connection->bodyReceived = 0;

    CFOptionFlags flags = kCFStreamEventOpenCompleted |
    kCFStreamEventHasBytesAvailable |
    kCFStreamEventErrorOccurred |
    kCFStreamEventEndEncountered;

    CFReadStreamSetClient(connection->stream, flags, readStreamEvent, NULL); // unregister the context
    setProxy(stream);

    CFStreamClientContext clientContext = {
        .version = 0,
        .info = (void *)connection,
        .retain = (void *(*)(void *))&noopRetain,
        .release = (void (*)(void *))&noopRelease
    };
    CFReadStreamSetClient(stream, flags, readStreamEvent, &clientContext);
    broadcastConnectionState(connection, false);
    return kRedirectFollowed;
}

// The NSURLErrorDomain code of an error of the HTTP stream.
static CFIndex URLErrorCodeForStreamError(CFErrorRef streamError) {
    CFStringRef domain = streamError != NULL ? CFErrorGetDomain(streamError) : NULL;
    CFIndex code = streamError != NULL ? CFErrorGetCode(streamError) : 0;
    if (domain == NULL) {
        return kCFURLErrorUnknown;
    }
    if (CFEqual(domain, kCFErrorDomainPOSIX)) {
        switch (code) {
            case ETIMEDOUT:
                return kCFURLErrorTimedOut;
            case ECONNRESET:
            case ECONNABORTED:
            case EPIPE:
            case ENOTCONN:
                return kCFURLErrorNetworkConnectionLost;
            case ENETDOWN:
            case ENETUNREACH:
                return kCFURLErrorNotConnectedToInternet;
            default:
                return kCFURLErrorCannotConnectToHost;
        }
    }
    if (CFEqual(domain, kCFErrorDomainOSStatus)) {
        switch (code) {
            case errSSLXCertChainInvalid:
                return kCFURLErrorServerCertificateUntrusted;
            case errSSLUnknownRootCert:
            case errSSLNoRootCert:
                return kCFURLErrorServerCertificateHasUnknownRoot;
            case errSSLCertExpired:
                return kCFURLErrorServerCertificateHasBadDate;
            case errSSLCertNotYetValid:
                return kCFURLErrorServerCertificateNotYetValid;
            default:
                return kCFURLErrorSecureConnectionFailed;
        }
    }
    if (CFEqual(domain, kCFErrorDomainCFNetwork)) {
        // an error of CFNetwork in this range already has the code wanted
        if (code <= kCFURLErrorUnknown && code >= kCFURLErrorCannotLoadFromNetwork) {
            return code;
        }
        if (code == kCFHostErrorHostNotFound || code == kCFHostErrorUnknown) {
            return kCFURLErrorCannotFindHost;
        }
        if (code == kCFErrorHTTPParseFailure) {
            return kCFURLErrorCannotParseResponse;
        }
        return kCFURLErrorNetworkConnectionLost;
    }
    return kCFURLErrorUnknown;
}

// A load whose network connection cannot be made, or breaks, fails with an error of NSURLErrorDomain that names the
// URL and has the error of the stream, if there is one, as the underlying error.
static void connectionNetworkFailed(struct _CFURLConnection *connection, CFIndex code, CFErrorRef streamError) {
    CFMutableDictionaryRef information = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    CFURLRef url = CFURLRequestGetURL(connection->request);
    if (url != NULL) {
        CFDictionarySetValue(information, kCFURLErrorFailingURLErrorKey, url);
        CFDictionarySetValue(information, kCFURLErrorFailingURLStringErrorKey, CFURLGetString(url));
    }
    if (streamError != NULL) {
        CFDictionarySetValue(information, kCFErrorUnderlyingErrorKey, streamError);
    }
    CFErrorRef error = CFErrorCreate(kCFAllocatorDefault, ErrorDomain, code, information);
    CFRelease(information);
    connectionFailed(connection, error);
    CFRelease(error);
}

// Whether the stream ended before the response body had the length its Content-Length field tells (RFC 9112, 6.3 and 8).
static Boolean bodyIsIncomplete(struct _CFURLConnection *connection) {
    CFHTTPMessageRef message = connection->response != NULL ? CFURLResponseGetHTTPResponse(connection->response) : NULL;
    CFIndex status = message != NULL ? CFHTTPMessageGetResponseStatusCode(message) : 0;
    if (status < 200 || status == 204 || status == 304) {
        return false;
    }
    CFStringRef method = connection->message != NULL ? CFHTTPMessageCopyRequestMethod(connection->message) : NULL;
    if (method != NULL) {
        Boolean isHead = CFStringCompare(method, CFSTR("HEAD"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
        CFRelease(method);
        if (isHead) {
            return false;
        }
    }
    CFStringRef coding = CFHTTPMessageCopyHeaderFieldValue(message, CFSTR("Transfer-Encoding"));
    if (coding != NULL) {
        CFRelease(coding);
        return false;
    }
    CFStringRef value = CFHTTPMessageCopyHeaderFieldValue(message, CFSTR("Content-Length"));
    if (value == NULL) {
        return false;
    }
    char text[32], *end;
    Boolean incomplete = false;
    if (CFStringGetCString(value, text, sizeof(text), kCFStringEncodingASCII)) {
        long long length = strtoll(text, &end, 10);
        incomplete = end != text && *end == 0 && connection->bodyReceived < length;
    }
    CFRelease(value);
    return incomplete;
}

static void readStreamEvent(CFReadStreamRef stream, CFStreamEventType type, void *clientCallBackInfo) {
    struct _CFURLConnection *connection = (struct _CFURLConnection *)clientCallBackInfo;
    connection->lastScheduleTime = CFAbsoluteTimeGetCurrent();

    if (connection->response == NULL) {
        RedirectOutcome redirect = kRedirectNone;
        CFHTTPMessageRef message = (CFHTTPMessageRef)CFReadStreamCopyProperty(stream, kCFStreamPropertyHTTPResponseHeader);
        if (message != NULL && CFHTTPMessageIsHeaderComplete(message)) {
            CFURLRef finalUrl = CFReadStreamCopyProperty(stream, kCFStreamPropertyHTTPFinalURL);
            CFURLResponseRef response = CFURLResponseCreateWithCFHTTPMessage(kCFAllocatorDefault, finalUrl, message);
            // the server's trust, for an https load
            CFTypeRef peerTrust = CFReadStreamCopyProperty(stream, kCFStreamPropertySSLPeerTrust);
            if (peerTrust != NULL) {
                __CFURLResponseSetSSLPeerTrust(response, peerTrust);
                CFRelease(peerTrust);
            }
            if (CFURLRequestShouldHandleCookes(connection->request)) {
                CFURLRef mainDocumentURL = CFURLRequestCopyMainDocumentURL(connection->request);
                CFHTTPCookieStorageRef cookieStorage = __CFURLStorageSessionCopyCookieStorageOrDefault(__CFURLRequestGetStorageSession(connection->request));
                CFHTTPCookieStorageSetCookiesWithResponseHeaderFieldsForMainDocument(cookieStorage, CFURLResponseGetHeaderFields(response), finalUrl, mainDocumentURL);
                CFRelease(cookieStorage);
                if (mainDocumentURL != NULL) {
                    CFRelease(mainDocumentURL);
                }
            }

            UInt32 statusCode = CFHTTPMessageGetResponseStatusCode(message);

            if (statusCode == 301 || statusCode == 302 || statusCode == 303 || statusCode == 307 || statusCode == 308) {
                redirect = followRedirect(connection, finalUrl, response, statusCode);
            }
            else if (statusCode == 401 || statusCode == 407) {
                CFHTTPAuthenticationRef auth = CFHTTPAuthenticationCreateFromResponse(kCFAllocatorDefault, message);
                if (auth != NULL && CFHTTPAuthenticationIsValid(auth, NULL)) {
                    // handle auth delegation here
                }
                if (auth != NULL) {
                    CFRelease(auth);
                }
            }
            if (redirect == kRedirectNone || redirect == kRedirectDeclined) {
                connectionGotResponse(connection, response);
            }
            if (redirect == kRedirectDeclined) {
                // a stored redirect response would be replayed without being followed
                connection->cachingState = kCachingStateNotCaching;
            }
            CFRelease(response);
            CFRelease(finalUrl);
        }
        if (message) {
            CFRelease(message);
        }
        if (redirect == kRedirectFollowed || redirect == kRedirectStopped) {
            return;
        }
    }

    switch (type) {
        case kCFStreamEventOpenCompleted:
            break;
        case kCFStreamEventHasBytesAvailable: {
            CFDataRef data = NULL;

            CFIndex length = 0;
            const UInt8 *streamBuffer = CFReadStreamGetBuffer(stream, 0, &length);
            if (streamBuffer) {
                data = CFDataCreate(kCFAllocatorDefault, streamBuffer, length);
            } else {
                UInt8 buffer[1024];
                length = CFReadStreamRead(stream, buffer, sizeof(buffer));
                data = CFDataCreate(kCFAllocatorDefault, buffer, length);
            }

            if (length > 0) {
                connection->bodyReceived += length;
                /* Only gzip and deflate bodies are decoded. Any other Content-Encoding value is delivered
                 * as received instead of failing the load with kCFURLErrorCannotDecodeRawData. */
                if (connection->contentEncoding == kContentEncodingGZIP ||
                    connection->contentEncoding == kContentEncodingDeflate) {
                    connectionDecodeData(connection, data);
                } else {
                    connectionGotData(connection, data);
                }
            }

            if (data) {
                CFRelease(data);
            }

            break;
        }
        case kCFStreamEventErrorOccurred: {
            CFErrorRef error = CFReadStreamCopyError(stream);
            connectionNetworkFailed(connection, URLErrorCodeForStreamError(error), error);
            if (error) {
                CFRelease(error);
            }
            break;
        }
        case kCFStreamEventEndEncountered:
            if (bodyIsIncomplete(connection)) {
                connectionNetworkFailed(connection, kCFURLErrorNetworkConnectionLost, NULL);
                break;
            }
            connectionFinished(connection);
            break;
    }

    checkTimeoutForActiveConnections();
}

CFURLConnectionRef CFURLConnectionCreate(CFAllocatorRef allocator, CFURLRequestRef request, const CFURLConnectionContext *ctx) {
    static const CFURLConnectionContext defaultContext = {
        .version = 0,
        .info = NULL,
        .retain = &noopRetain,
        .release = &noopRelease,
        .copyDescription = &pointerDescription,
        .equal = &pointerEqual,
        .hash = &pointerHash,
        .canAuth = &noopCanAuth,
        .cancelledAuthChallenge = &noopCancel,
        .failed = &noopFailure,
        .receivedAuthChallenge = &noopSend,
        .sendRequestForAuthChallenge = &noopAuth,
        .useCredentialStorage = &noopCredentialStorage,
    };

    CFIndex size = sizeof(struct _CFURLConnection) - sizeof(CFRuntimeBase);
    struct _CFURLConnection *connection = (struct _CFURLConnection *)_CFRuntimeCreateInstance(allocator, CFURLConnectionGetTypeID(), size, NULL);

    connection->finished = false;
    connection->addedStoreCookie = false;

    connection->request = (CFURLRequestRef)CFRetain(request);

    if (ctx == NULL) {
        ctx = &defaultContext;
    }

    connection->context.version = ctx->version;
    connection->context.retain = ctx->retain ? ctx->retain : noopRetain;
    connection->context.release = ctx->release ? ctx->release : noopRelease;
    connection->context.copyDescription = ctx->copyDescription ? ctx->copyDescription : pointerDescription;
    connection->context.equal = ctx->equal ? ctx->equal : pointerEqual;
    connection->context.hash = ctx->hash ? ctx->hash : pointerHash;
    connection->context.handledByProtocol = ctx->handledByProtocol ? ctx->handledByProtocol : noopHandledByProtocol;
    connection->context.canAuth = ctx->canAuth ? ctx->canAuth : noopCanAuth;
    connection->context.cancelledAuthChallenge = ctx->cancelledAuthChallenge ? ctx->cancelledAuthChallenge : noopCancel;
    connection->context.failed = ctx->failed ? ctx->failed : noopFailure;
    connection->context.receivedAuthChallenge = ctx->receivedAuthChallenge ? ctx->receivedAuthChallenge : noopReceive;
    connection->context.sendRequestForAuthChallenge = ctx->sendRequestForAuthChallenge ? ctx->sendRequestForAuthChallenge : noopAuth;
    connection->context.useCredentialStorage = ctx->useCredentialStorage ? ctx->useCredentialStorage : noopCredentialStorage;
    connection->context.info = (void *)connection->context.retain(ctx->info);

    connection->source = NULL;
    connection->error = NULL;
    connection->response = NULL;
    connection->eventsLock = OS_SPINLOCK_INIT;
    connection->runLoop = NULL;
    connection->handler = (CFURLConnectionHandlerContext){0};
    connection->createdTime = CFAbsoluteTimeGetCurrent();
    connection->cachingState = kCachingStateNotCaching;
    connection->cachedDataArray = NULL;
    connection->contentEncoding = kContentEncodingUnknown;
    if (connection->createdTime <= 0) {
        connection->createdTime = CFURLREQUEST_MIN_TIMEOUT;
    }
    connection->isFile = hasScheme(CFURLRequestGetURL(request), CFSTR("file"));
    connection->isData = hasScheme(CFURLRequestGetURL(request), CFSTR("data"));
    if (connection->isData) {
        connection->message = NULL;
        connection->stream = NULL;
    } else if (connection->isFile) {
        connection->message = NULL;
        connection->stream = CFReadStreamCreateWithFile(kCFAllocatorDefault, CFURLRequestGetURL(request));
    } else {
        connection->message = CFHTTPMessageCreateRequestFromURLRequest(kCFAllocatorDefault, request);
        if (connection->message) {
            connection->stream = CFReadStreamCreateForHTTPRequest(kCFAllocatorDefault, connection->message);
        }
        else {
            connection->stream = NULL;
        }
    }

    CFOptionFlags flags = kCFStreamEventOpenCompleted |
    kCFStreamEventHasBytesAvailable |
    kCFStreamEventErrorOccurred |
    kCFStreamEventEndEncountered;

    if (!connection->isFile && !connection->isData) {
        setProxy(connection->stream);
    }

    CFStreamClientContext clientContext = {
        .version = 0,
        .info = (void *)connection,
        .retain = (void *(*)(void *))&noopRetain,
        .release = (void (*)(void *))&noopRelease
    };
    if (!connection->isData) {
        CFReadStreamSetClient(connection->stream, flags, readStreamEvent, &clientContext);
    }

    connection->zStream = malloc(sizeof(z_stream));
    connection->zStream->zalloc = Z_NULL;
    connection->zStream->zfree = Z_NULL;
    connection->zStream->opaque = Z_NULL;
    connection->zStream->avail_in = 0;
    connection->zStream->next_in = 0;
    inflateInit2(connection->zStream, (MAX_WBITS + 32));

    return connection;
}

void CFURLConnectionSetHandler(CFURLConnectionRef conn, const CFURLConnectionHandlerContext *handlerContext) {
    struct _CFURLConnection *connection = (struct _CFURLConnection *)conn;
    if (connection->handler.info) {
        connection->handler.release(connection->handler.info);
    }
    connection->handler = *handlerContext;
    if (!connection->handler.retain) {
        connection->handler.retain = &noopRetain;
    }
    if (!connection->handler.release) {
        connection->handler.release = &noopRelease;
    }
    if (!connection->handler.copyDescription) {
        connection->handler.copyDescription = &pointerDescription;
    }
    if (!connection->handler.equal) {
        connection->handler.equal = &pointerEqual;
    }
    if (!connection->handler.hash) {
        connection->handler.hash = &pointerHash;
    }
    connection->handler.info = connection->handler.retain(connection->handler.info);
}

static void connectionSourcePerform(struct _CFURLConnection *connection) {
    ConnectionEvent *event;
    while (!connection->defersCallbacks && (event = dequeueConnectionEvent(connection))) {
        switch (event->type) {
            case kConnectionEventGotResponse: {
                if (connection->handler.response) {
                    connection->handler.response(connection->handler.info,
                                                 (CFURLResponseRef)event->payload);
                }
                break;
            }
            case kConnectionEventGotData: {
                if (connection->handler.data) {
                    connection->handler.data(connection->handler.info,
                                             (CFDataRef)event->payload);
                }
                break;
            }
            case kConnectionEventFailed: {
                if (connection->context.failed) {
                    connection->context.failed(connection->handler.info,
                                               (CFErrorRef)event->payload);
                }
                break;
            }
            case kConnectionEventFinished: {
                finishCaching(connection);
                if (connection->handler.finished) {
                    connection->handler.finished(connection->handler.info);
                }
                break;
            }
            default: {
                assert(false);
                CFRelease(event);
                continue;
            }
        }
        Boolean finished = (event->type & kConnectionEventFinishedBit) != 0;
        CFRelease(event);

        if (finished) {
            unscheduleFromRunLoops(connection);
            break;
        }
    }
}

static void unscheduleFromRunLoops(struct _CFURLConnection *connection) {
    pthread_mutex_lock(&connection->modeLock);
    CFRunLoopSourceRef source = removeSourceLocked(connection, connection->runLoop, NULL);
    pthread_mutex_unlock(&connection->modeLock);
    if (source)
        CFRelease(source);
}

void CFURLConnectionScheduleWithRunLoop(CFURLConnectionRef conn, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    struct _CFURLConnection *connection = (struct _CFURLConnection*)conn;

    pthread_mutex_lock(&connection->modeLock);
    Boolean createdSource = false;
    if(connection->source == NULL) {
        CFRunLoopSourceContext context = {
            .version = 0,
            .info = connection,
            .perform = (void (*)(void *))&connectionSourcePerform,
            .retain = &CFRetain,
            .release = &CFRelease
        };
        connection->source = CFRunLoopSourceCreate(NULL, 0, &context);
        if (connection->runLoop != NULL)
            CFRelease(connection->runLoop);
        // The run loop the source goes into, which need not be the caller's: it is the one woken when events arrive.
        connection->runLoop = (CFRunLoopRef)CFRetain(runLoop);
        if (connection->modes == NULL)
            connection->modes = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
        createdSource = true;
    }

    CFArrayAppendValue(connection->modes, runLoopMode);
    CFRunLoopAddSource(runLoop, connection->source, runLoopMode);
    if (createdSource)
    {
        // Events queued while the connection was not scheduled are delivered through the new source.
        OSSpinLockLock(&connection->eventsLock);
        if (connection->events != NULL && CFArrayGetCount(connection->events) > 0)
            CFRunLoopSourceSignal(connection->source);
        OSSpinLockUnlock(&connection->eventsLock);
        CFRelease(connection->source);
    }
    pthread_mutex_unlock(&connection->modeLock);
    CFRunLoopWakeUp(runLoop);
}

void CFURLConnectionUnscheduleFromRunLoop(CFURLConnectionRef conn, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    struct _CFURLConnection *connection = (struct _CFURLConnection*)conn;

    pthread_mutex_lock(&connection->modeLock);
    CFRunLoopSourceRef source = removeSourceLocked(connection, runLoop, runLoopMode);
    pthread_mutex_unlock(&connection->modeLock);
    if (source)
        CFRelease(source);
}

static void enqueueConnection(CFURLConnectionRef connection) {
    pthread_mutex_lock(&managerLock);

    if (enqueuedConnections == NULL) {
        enqueuedConnections = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    }

    if (managerSource == NULL) {
        pthread_t t;
        pthread_create(&t, NULL, &CFURLConnectionManager, NULL);

        while (!s_managerLoopWokeUp) {
            pthread_cond_wait(&managerCondition, &managerLock);
        }
    }

    Boolean needSchedule = true;
    if (connection->context.handledByProtocol) {
        if (connection->context.handledByProtocol(connection->handler.info)) {
            needSchedule = false;
        }
    }

    if (needSchedule) {
        CFArrayInsertValueAtIndex(enqueuedConnections, CFArrayGetCount(enqueuedConnections), connection);
    }

    pthread_mutex_unlock(&managerLock);
    CFRunLoopSourceSignal(managerSource);
    CFRunLoopWakeUp(managerLoop);
}

static void requeueConnection(CFURLConnectionRef connection) {
    pthread_mutex_lock(&managerLock);
    CFArrayInsertValueAtIndex(enqueuedConnections, 0, connection);
    pthread_mutex_unlock(&managerLock);
}

static CFURLConnectionRef CF_RETURNS_RETAINED dequeueConnection() {
    CFURLConnectionRef connection = NULL;
    pthread_mutex_lock(&managerLock);
    if (CFArrayGetCount(enqueuedConnections) > 0) {
        connection = (CFURLConnectionRef)CFRetain(CFArrayGetValueAtIndex(enqueuedConnections, 0));
        CFArrayRemoveValueAtIndex(enqueuedConnections, 0);
    }
    pthread_mutex_unlock(&managerLock);
    return connection;
}

static void checkTimeoutForConnectionsInQueue() {
    CFIndex i;
    struct _CFURLConnection *connectionTimeout = NULL;
    pthread_mutex_lock(&managerLock);
    for (i = 0; i < CFArrayGetCount(enqueuedConnections); i++) {
        CFURLConnectionRef connection = (CFURLConnectionRef)CFArrayGetValueAtIndex(enqueuedConnections, i);
        CFTimeInterval effectiveTimeoutValue = CFURLRequestGetTimeout(connection->request);
        if (effectiveTimeoutValue > 0 && CFAbsoluteTimeGetCurrent() - connection->createdTime > effectiveTimeoutValue) {
            connectionTimeout = (struct _CFURLConnection *)connection;
            break;
        }
    }

    if (connectionTimeout) {
        CFErrorRef timeoutError = CFErrorCreate(kCFAllocatorDefault, ErrorDomain, kCFURLErrorTimedOut, nil);
        connectionFailed(connectionTimeout, timeoutError);
        CFArrayRemoveValueAtIndex(enqueuedConnections, i);
        CFRelease(timeoutError);
    }
    pthread_mutex_unlock(&managerLock);
}

static void updateQueue(void *ctx) {
    checkTimeoutForConnectionsInQueue();
    CFRunLoopRef runLoop = CFRunLoopGetCurrent();
    // Only this thread changes activeConnections. openConnection() is called without queue_lock: a cached
    // response finishes the connection, which takes the lock, and it calls into the client's cache.
    for (int i = 0; i < NUM_QUEUES; i++) {
        struct _CFURLConnection *connection = (struct _CFURLConnection *)activeConnections[i];
        if (connection == NULL) {
            continue;
        }
        // Read once: a later cancel signals managerSource, and the next pass closes the stream and drops the
        // connection. Dropping it here could free it while the stream that was just opened still points at it.
        OSSpinLockLock(&queue_lock);
        Boolean valid = connection->valid;
        Boolean stopped = !connection->streamValid || !valid;
        // not after a cancel: the redirected request must not be sent
        Boolean reopen = valid && connection->replacementStream != NULL;
        OSSpinLockUnlock(&queue_lock);
        if (stopped && connection->stream != NULL) {
            CFReadStreamClose(connection->stream);
            CFReadStreamUnscheduleFromRunLoop(connection->stream, runLoop, kCFRunLoopCommonModes);
            if (reopen) {
                CFRelease(connection->stream);
                connection->stream = connection->replacementStream;
                connection->replacementStream = NULL;
                openConnection(connection);
            }
        }
        if (!valid) {
            OSSpinLockLock(&queue_lock);
            activeConnections[i] = NULL;
            OSSpinLockUnlock(&queue_lock);
            CFRelease(connection);
        }
    }
    while (true) {
        struct _CFURLConnection *connection = (struct _CFURLConnection *)dequeueConnection();
        if (connection != NULL) {
            int found = -1;
            OSSpinLockLock(&queue_lock);
            for (int i = 0; i < NUM_QUEUES; i++) {
                if (activeConnections[i] == NULL) {
                    // dequeueConnection returns retained, so we don't retain here
                    activeConnections[i] = connection;
                    found = i;
                    break;
                }
            }
            OSSpinLockUnlock(&queue_lock);
            if (found >= 0) {
                connection->valid = true;
                openConnection(connection);
            } else {
                requeueConnection(connection);
                // dequeueConnection returns retained, so release here
                CFRelease(connection);
                break;
            }
        } else {
            break;
        }
    }
}

static void runloop_callback(CFRunLoopObserverRef observer, CFRunLoopActivity activity, void *info) {
    cfurlconnection_runloop_info *rlInfo = info;
    switch (activity) {
        case kCFRunLoopEntry:
            rlInfo->pool_context = _objc_autoreleasePoolPush();
            break;
        case kCFRunLoopBeforeTimers:
            _objc_autoreleasePoolPop(rlInfo->pool_context);
            rlInfo->pool_context = _objc_autoreleasePoolPush();
            break;
        case kCFRunLoopExit:
            _objc_autoreleasePoolPop(rlInfo->pool_context);
            break;
        default:
            break;
    }
}

static void *CFURLConnectionManager(void *ctx) {
    pthread_mutex_lock(&managerLock);
    managerLoop = CFRunLoopGetCurrent();
    CFRunLoopSourceContext context = {
        .version = 0,
        .perform = (void (*)(void *))&updateQueue,
    };
    managerSource = CFRunLoopSourceCreate(NULL, 0, &context);

    // Use an observer to push and pop autoreleases
    CFRunLoopObserverContext obsContext = {
        .version = 0,
        .info = &s_runLoopInfo,
    };

    CFRunLoopObserverRef observer = CFRunLoopObserverCreate(kCFAllocatorDefault,
                                                            /* Once for entry and another for exit of the event loop 
                                                             * as well as per handling of sources and timers
                                                             */
                                                            kCFRunLoopEntry | kCFRunLoopExit | kCFRunLoopBeforeTimers,
                                                            /* Repeats */
                                                            1,
                                                            /* Order */
                                                            0,
                                                            (CFRunLoopObserverCallBack)&runloop_callback,
                                                            &obsContext);

    CFRunLoopAddObserver(managerLoop, observer, kCFRunLoopDefaultMode);
    CFRelease(observer);

    CFRunLoopAddSource(managerLoop, managerSource, kCFRunLoopCommonModes);
    CFRunLoopWakeUp(managerLoop);
    s_managerLoopWokeUp = 1;
    pthread_cond_broadcast(&managerCondition);
    pthread_mutex_unlock(&managerLock);
    SInt32 status = 0;
    do {
        CFRunLoopRun();
    } while(status != kCFRunLoopRunFinished && status != kCFRunLoopRunStopped);
    DEBUG_BREAK(); // never gets to here.... lets hope
    return NULL;
}

void CFURLConnectionStart(CFURLConnectionRef conn) {
    enqueueConnection(conn);
}

// While DEFERS is true the connection delivers none of its events (response, data, completion, failure) to the
// handler; they are delivered in order once it is false again. The connection itself keeps loading.
__attribute__((visibility("hidden"))) void __CFURLConnectionSetDefersCallbacks(CFURLConnectionRef conn, Boolean defers) {
    struct _CFURLConnection *connection = (struct _CFURLConnection *)conn;
    connection->defersCallbacks = defers;
    if (!defers)
        signalConnectionSource(connection);
}

void CFURLConnectionCancel(CFURLConnectionRef conn) {
    struct _CFURLConnection *connection = (struct _CFURLConnection*)conn;
    broadcastConnectionState(connection, true);
}

Boolean CFURLConnectionGetResponse(CFURLConnectionRef conn, CFURLResponseRef *response, CFErrorRef *error) {
    struct _CFURLConnection *connection = (struct _CFURLConnection *)conn;
    Boolean success = false;
    if (response != NULL && connection->response != NULL) {
        *response = (CFURLResponseRef)CFRetain(connection->response);
    } else if (response != NULL) {
        *response = NULL;
    }

    if (error != NULL && connection->error != NULL) {
        *error = (CFErrorRef)CFRetain(connection->error);
    } else if (error != NULL) {
        *error = NULL;
    }

    return connection->error == NULL;
}

static Boolean canAuth(const void *info, CFURLProtectionSpaceRef space) {
    return true;
}

static void cancelledAuthChallenge(const void *info, CFURLAuthChallengeRef challenge) {

}

static void failed(const void *info, CFErrorRef error) {

}

static void receivedAuthChallenge(const void *info, CFURLAuthChallengeRef challenge) {

}

static void sendRequestForAuthChallenge(const void *info, CFURLAuthChallengeRef challenge) {

}

static Boolean useCredentialStorage(const void *info) {
    return true;
}

Boolean CFURLConnectionIsFinished(CFURLConnectionRef connection) {
    return connection->finished;
}

static void connectionRequestDataEvent(CFMutableDataRef buffer, CFDataRef data) {
    CFDataAppendBytes(buffer, CFDataGetBytePtr(data), CFDataGetLength(data));
}

Boolean CFURLConnectionSendSynchronousRequest(CFURLRequestRef request, CFDataRef *data, CFURLResponseRef *response, CFErrorRef *error) {
    CFMutableDataRef buffer = CFDataCreateMutable(kCFAllocatorDefault, 0);

    CFURLConnectionContext ctx = {
        .version = 0,
        .info = buffer,
        .retain = &CFRetain,
        .release = &CFRelease,
        .copyDescription = &CFCopyDescription,
        .equal = &CFEqual,
        .hash = &CFHash,
        .canAuth = &canAuth,
        .cancelledAuthChallenge = &cancelledAuthChallenge,
        .failed = &failed,
        .receivedAuthChallenge = &receivedAuthChallenge,
        .sendRequestForAuthChallenge = &sendRequestForAuthChallenge,
        .useCredentialStorage = &useCredentialStorage,
    };
    CFURLConnectionHandlerContext handler = {
        .version = 0,
        .info = buffer,
        .data = (void (*)(const void *info, CFDataRef data))&connectionRequestDataEvent
    };
    CFURLConnectionRef connection = CFURLConnectionCreate(kCFAllocatorDefault, request, &ctx);
    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFTimeInterval timeout = CFURLRequestGetTimeout(request);
    // A request with a timeout of 0 still loads (observed on macOS 26.7.3);
    // give it the default one.
    if (!(timeout > 0)) {
        timeout = 60;
    }
    CFURLConnectionScheduleWithRunLoop(connection, rl, _kCFURLConnectionPrivateRunLoopMode);
    CFURLConnectionSetHandler(connection, &handler);
    CFURLConnectionStart(connection);
    CFTimeInterval later = CFAbsoluteTimeGetCurrent() + timeout;
    SInt32 status = 0;
    do {
        status = CFRunLoopRunInMode(_kCFURLConnectionPrivateRunLoopMode, timeout, true);
    } while(status != kCFRunLoopRunFinished && status != kCFRunLoopRunStopped &&
            (0 < (timeout = (later - CFAbsoluteTimeGetCurrent()))));

    if (data) {
        *data = buffer;
    }
    Boolean success = CFURLConnectionGetResponse(connection, response, error);
    CFRelease(connection);
    return (0 < timeout) ? success : false;
}

#if __BLOCKS__
void CFURLConnectionSendAsynchronousRequest(CFURLRequestRef request, void (^handler)(CFURLResponseRef, CFDataRef, CFErrorRef)) {
    CFURLRequestRef req = (CFURLRequestRef)CFRetain(request);
    // I have a feeling this is actually upside down; synchronous waits on the async instead of async calling sync
    // but this should be good enough for now...
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        CFErrorRef error = NULL;
        CFDataRef data = NULL;
        CFURLResponseRef response = NULL;
        CFURLConnectionSendSynchronousRequest(req, &data, &response, &error);
        if (handler) {
            handler(response, data, error);
        }
        if (data != NULL) {
            CFRelease(data);
        }
        if (error != NULL) {
            CFRelease(error);
        }
        if (response != NULL) {
            CFRelease(response);
        }
        CFRelease(req);
    });
}
#endif /* __BLOCKS__ */

static void setProxy(CFReadStreamRef stream) {
    if (!stream) {
        return;
    }

    CFDictionaryRef proxySettings = CFNetworkCopySystemProxySettings();
    if (proxySettings) {
        CFReadStreamSetProperty(stream, kCFStreamPropertyHTTPProxy, proxySettings);
        CFRelease(proxySettings);
    }
}

static void startCaching(struct _CFURLConnection *connection) {
    if (connection->cachingState != kCachingStateNotCaching) {
        return;
    }

    Boolean cacheable = _CFURLResponseIsCacheableWithRequest(connection->response, connection->request);
    if (!cacheable) {
        return;
    }

    connection->cachingState = kCachingStateCaching;

    if (!connection->cachedDataArray) {
        connection->cachedDataArray = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    } else {
        CFArrayRemoveAllValues(connection->cachedDataArray);
    }
}

static void cacheData(struct _CFURLConnection *connection, CFDataRef data) {
    if (connection->cachingState != kCachingStateCaching || data == NULL || CFDataGetLength(data) == 0) {
        return;
    }

    size_t maxCachedDataSize = 0;
    {
        CFURLCacheRef cache = __CFURLStorageSessionCopyCacheOrShared(__CFURLRequestGetStorageSession(connection->request));
        if (cache) {
            // In documentation for 'connection:willCacheResponse:' Apple specifies
            // that cache entry must not be larger than 5% of the disk cache size.
            maxCachedDataSize = CFURLCacheDiskCapacity(cache) / 20;
            CFRelease(cache);
        }
    }

    size_t cachedDataSize = 0;
    {
        for (CFIndex i = 0; i != CFArrayGetCount(connection->cachedDataArray); ++i) {
            CFDataRef cachedData = (CFDataRef)CFArrayGetValueAtIndex(
                connection->cachedDataArray,
                i);
            cachedDataSize += CFDataGetLength(cachedData);
        }
        cachedDataSize += CFDataGetLength(data);
    }

    if (cachedDataSize > maxCachedDataSize) {
        // Stop caching
        connection->cachingState = kCachingStateNotCaching;
        CFArrayRemoveAllValues(connection->cachedDataArray);
    } else {
        CFArrayAppendValue(connection->cachedDataArray, data);
    }
}

static void finishCaching(struct _CFURLConnection *connection) {
    if (connection->cachingState != kCachingStateCaching) { // TODO: guard by lock
        return;
    }

    CFMutableDataRef cachedData;
    {
        CFIndex dataSize = 0;
        for (CFIndex i = 0; i != CFArrayGetCount(connection->cachedDataArray); ++i) {
            CFDataRef data = (CFDataRef)CFArrayGetValueAtIndex(connection->cachedDataArray, i);
            dataSize += CFDataGetLength(data);
        }

        cachedData = CFDataCreateMutable(kCFAllocatorDefault, dataSize);
        if (cachedData) {
            for (CFIndex i = 0; i != CFArrayGetCount(connection->cachedDataArray); ++i) {
                CFDataRef data = (CFDataRef)CFArrayGetValueAtIndex(connection->cachedDataArray, i);
                CFDataAppendBytes(cachedData, CFDataGetBytePtr(data), CFDataGetLength(data));
            }
        }
    }

    if (!cachedData) {
        return;
    }

    CFCachedURLResponseRef originalCachedResponse = CFCachedURLResponseCreate(
        kCFAllocatorDefault,
        connection->response,
        cachedData,
        NULL,
        CFURLCacheStorageAllowed /* TODO: get this from request */);
    CFRelease(cachedData);

    CFCachedURLResponseRef cachedResponse = connection->handler.cache ? // TODO: guard
        connection->handler.cache(connection->handler.info, originalCachedResponse):
        originalCachedResponse;
    if (cachedResponse) {
        CFURLCacheRef cache = __CFURLStorageSessionCopyCacheOrShared(__CFURLRequestGetStorageSession(connection->request));
        if (cache) {
            CFURLCacheAddCachedResponseForRequest(cache, cachedResponse, connection->request);
            CFRelease(cache);
        }
    }
    CFRelease(originalCachedResponse);
}

static Boolean replayCached(struct _CFURLConnection *connection) {
    Boolean result = false;

    CFCachedURLResponseRef cachedResponse = NULL;
    CFDataRef data = NULL;
    do {
        CFURLCacheRef cache = __CFURLStorageSessionCopyCacheOrShared(__CFURLRequestGetStorageSession(connection->request));
        if (cache) {
            cachedResponse = CFURLCacheCopyResponseForRequest(cache, connection->request);
            CFRelease(cache);
        }
        if (!cachedResponse) {
            break;
        }

        CFURLResponseSource responseSource = _CFURLResponseChooseSourceWithRequest(
            CFCachedURLResponseGetResponse(cachedResponse),
            connection->request,
            CFAbsoluteTimeGetCurrent());
#ifdef TODO_CONDITIONAL_CACHE
        if (responseSource == kCFURLResponseSourceConditionalCache) {
            ...
        }
#endif
        if (responseSource != kCFURLResponseSourceCache) {
            break;
        }

        if (!CFCachedURLResponseLoadData(cachedResponse, &data)) {
            break;
        }

        connection->cachingState = kCachingStateReplayingCached;

        CFURLResponseRef response = CFCachedURLResponseGetResponse(cachedResponse);
        queueConnectionEvent(connection, kConnectionEventGotResponse, response);

        if (CFDataGetLength(data)) {
            queueConnectionEvent(connection, kConnectionEventGotData, data);
        }

        queueConnectionEvent(connection, kConnectionEventFinished, NULL);

        broadcastConnectionState(connection, true);

        result = true;
    } while (0);
    if (cachedResponse) {
        CFRelease(cachedResponse);
    }
    if (data) {
        CFRelease(data);
    }

    return result;
}

static ContentEncoding parseContentEncoding(CFURLResponseRef response) {
    // a response that is no HTTP response (that of a file) has no header fields
    CFDictionaryRef headerFields = CFURLResponseGetHeaderFields(response);
    CFStringRef value = headerFields ? (CFStringRef)CFDictionaryGetValue(headerFields, CFSTR("Content-Encoding")) : NULL;

    if (!value) {
        return kContentEncodingNone;
    }
    if (CFStringCompare(value, CFSTR("gzip"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
        return kContentEncodingGZIP;
    }
    if (CFStringCompare(value, CFSTR("deflate"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
        return kContentEncodingDeflate;
    }
    return kContentEncodingUnknown;
}
