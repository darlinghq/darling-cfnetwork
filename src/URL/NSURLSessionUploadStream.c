//
//  NSURLSessionUploadStream.c
//  CFNetwork
//

#include "NSURLSessionUploadStream.h"

int64_t _NSURLSessionUploadParseLength(const char *value)
{
    if (value == NULL || *value == '\0')
        return -1;
    int64_t length = 0;
    for (; *value != '\0'; value++)
    {
        if (*value < '0' || *value > '9' || length > (INT64_MAX - 9) / 10)
            return -1;
        length = length * 10 + (*value - '0');
    }
    return length;
}

static size_t readCallback(char *buffer, size_t size, size_t count, void *info)
{
    _NSURLSessionUpload *upload = info;
    size_t room = size * count;
    if (upload->rejected)
        return 0;
    if (upload->length >= 0)
    {
        // Bytes past the declared length are not part of the body.
        int64_t left = upload->length - upload->readSoFar;
        if ((int64_t)room > left)
            room = (size_t)left;
        if (room == 0)
            return 0;
    }

    long result = upload->read(upload->info, buffer, room);
    upload->waiting = result == _NSURLSessionUploadSourceWait;
    if (upload->waiting)
        return CURL_READFUNC_PAUSE;
    if (result < 0)
    {
        upload->failure = _NSURLSessionUploadReadFailed;
        return CURL_READFUNC_ABORT;
    }
    if (result == _NSURLSessionUploadSourceEnd && upload->length >= 0)
    {
        upload->failure = _NSURLSessionUploadEndedEarly;
        return CURL_READFUNC_ABORT;
    }
    upload->readSoFar += result;
    return (size_t)result;
}

const char *_NSURLSessionUploadConfigure(_NSURLSessionUpload *upload, CURL *easy,
    CURLcode (*setopt)(CURL *, CURLoption, ...))
{
    setopt(easy, CURLOPT_POST, 1L);
    setopt(easy, CURLOPT_READFUNCTION, readCallback);
    setopt(easy, CURLOPT_READDATA, upload);
    setopt(easy, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)upload->length);
    return upload->length < 0 ? "Transfer-Encoding: chunked" : NULL;
}

int _NSURLSessionUploadResponseArrived(_NSURLSessionUpload *upload, long status)
{
    if (status < 300)
        return 0;
    upload->rejected = 1;
    int waiting = upload->waiting;
    upload->waiting = 0;
    return waiting;
}

int64_t _NSURLSessionUploadBodyBytes(const _NSURLSessionUpload *upload, int64_t uploaded)
{
    if (upload->length < 0 && uploaded > upload->readSoFar)
        return upload->readSoFar;
    return uploaded;
}
