//
//  NSURLSessionTLS.h
//  CFNetwork
//
//  The TLS settings of an NSURLSession transfer, applied to its libcurl handle.
//

#ifndef _NSURLSESSIONTLS_H
#define _NSURLSESSIONTLS_H

#include <curl/curl.h>
#include <stdint.h>

// Versions are tls_protocol_version_t wire values (0x0301 is TLS 1.0).
enum {
    _NSURLSessionTLSUnset = 0,
    // A version set by the application that has no TLS equivalent.
    _NSURLSessionTLSUnsupported = 0xffff,
};

// The minimum and maximum of the two configuration properties that set them.
typedef struct {
    uint16_t minimum, legacyMinimum, maximum, legacyMaximum;
} _NSURLSessionTLSVersions;

// Keeps certificate verification on and limits easy to the versions: the higher
// of the minimums and the lower of the maximums that are set. Returns an error
// if they cannot be asked of libcurl; the transfer must then not be made. A
// minimum of 1.3 is refused with libcurl's SecureTransport backend, which
// ignores a failure to set it.
CURLcode _NSURLSessionTLSConfigure(CURL *easy, CURLcode (*setopt)(CURL *, CURLoption, ...),
    CURLcode (*getinfo)(CURL *, CURLINFO, ...), _NSURLSessionTLSVersions versions);

// Whether a transfer failed with code because libcurl cannot do the minimum.
int _NSURLSessionTLSIsRefusal(CURLcode code, _NSURLSessionTLSVersions versions);

#endif
