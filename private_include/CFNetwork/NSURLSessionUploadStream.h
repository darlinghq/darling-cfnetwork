//
//  NSURLSessionUploadStream.h
//  CFNetwork
//
//  A request body read from a stream, sent by libcurl's read callback.
//

#ifndef _NSURLSESSIONUPLOADSTREAM_H
#define _NSURLSESSIONUPLOADSTREAM_H

#include <curl/curl.h>
#include <stddef.h>
#include <stdint.h>

// What a source's read returns besides a byte count.
enum {
    _NSURLSessionUploadSourceEnd = 0,
    _NSURLSessionUploadSourceError = -1,
    _NSURLSessionUploadSourceWait = -2, // nothing to read yet; must not block
};

typedef enum {
    _NSURLSessionUploadSucceeding,
    _NSURLSessionUploadReadFailed,
    _NSURLSessionUploadEndedEarly, // before the declared Content-Length
} _NSURLSessionUploadFailure;

typedef struct {
    long (*read)(void *info, char *buffer, size_t length);
    void *info;
    int64_t length; // -1 if unknown
    int64_t readSoFar;
    // The transfer's sending side is paused until the source has bytes.
    int waiting;
    // An error status is in: nothing more is sent from the source.
    int rejected;
    _NSURLSessionUploadFailure failure;
} _NSURLSessionUpload;

// The value of a Content-Length field, or -1 if it is absent or not a length.
int64_t _NSURLSessionUploadParseLength(const char *value);

// Makes easy send upload as the body of a POST; the caller sets another method
// with CURLOPT_CUSTOMREQUEST. Returns a header line the request needs, or NULL.
const char *_NSURLSessionUploadConfigure(_NSURLSessionUpload *upload, CURL *easy,
    CURLcode (*setopt)(CURL *, CURLoption, ...));

// Call with the status of the final response. On an error status the read
// callback only pauses from then on, without ending the body: a last chunk would
// pass a cut-off body for a complete one (RFC 9112 9.5). The caller keeps
// clearing waiting and unpausing, outside any libcurl callback; libcurl 7.64.1
// drops the sending side once the response ends, and the pause with it.
void _NSURLSessionUploadResponseArrived(_NSURLSessionUpload *upload, long status);

// The body bytes among the uploaded ones that libcurl reports, which include
// the framing of a chunked body.
int64_t _NSURLSessionUploadBodyBytes(const _NSURLSessionUpload *upload, int64_t uploaded);

#endif
