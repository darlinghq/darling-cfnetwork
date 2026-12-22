// The HTTP/2 and HTTP/3 version constants, so that programs which import them
// can be loaded. They add no HTTP/2 or HTTP/3 support.
//
// Names, types and availability are from Apple's public documentation of
// kCFHTTPVersion2_0 and kCFHTTPVersion3_0. The documentation does not give the
// string values. They are UNVERIFIED on macOS: they follow the form of
// kCFHTTPVersion1_1 ("HTTP/1.1") and what independent reimplementations use.

#include <CoreFoundation/CoreFoundation.h>

CF_EXPORT CFStringRef const kCFHTTPVersion2_0 CF_AVAILABLE(10_10, 8_0);
CF_EXPORT CFStringRef const kCFHTTPVersion3_0 CF_AVAILABLE(10_15, 13_0);

CFStringRef const kCFHTTPVersion2_0 = CFSTR("HTTP/2.0");
CFStringRef const kCFHTTPVersion3_0 = CFSTR("HTTP/3.0");
