// The stream request body of NSURLSession, src/URL/NSURLSessionUploadStream.c,
// sent through libcurl to tests/urlsession-test-server.py. Runs on the host:
//
//   cc -O2 -Iprivate_include/CFNetwork tests/nsurlsession-upload-stream.c src/URL/NSURLSessionUploadStream.c -lcurl -o upload-stream
//   python3 tests/urlsession-test-server.py 8766 &
//   ./upload-stream http://127.0.0.1:8766

#include "NSURLSessionUploadStream.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;
static const char *base;

#define EXPECT(condition, name) \
    do { if (!(condition)) { printf("FAIL: %s: %s\n", name, #condition); failures++; } } while (0)

// Hands out text three bytes at a time, with nothing ready before each piece.
typedef struct {
    const char *text;
    size_t offset;
    int ready;
    long last; // returned once text is used up
    int waits;
    int stall; // never has anything
} Source;

static long readSource(void *info, char *buffer, size_t length)
{
    Source *source = info;
    if (!source->ready || source->stall)
    {
        source->ready = 1;
        source->waits++;
        return _NSURLSessionUploadSourceWait;
    }
    size_t left = strlen(source->text) - source->offset;
    if (left == 0)
        return source->last;
    if (length > 3)
        length = 3;
    if (length > left)
        length = left;
    memcpy(buffer, source->text + source->offset, length);
    source->offset += length;
    source->ready = 0;
    return (long)length;
}

static size_t collect(char *bytes, size_t size, size_t count, void *info)
{
    strncat(info, bytes, size * count < 4000 - strlen(info) ? size * count : 4000 - strlen(info));
    return size * count;
}

static _NSURLSessionUpload *current;
static int64_t bodyBytes; // as last reported
static int resume;

static size_t header(char *bytes, size_t size, size_t count, void *info)
{
    int status;
    if (sscanf(bytes, "HTTP/1.1 %d", &status) == 1 && status >= 200)
        resume = _NSURLSessionUploadResponseArrived(current, status);
    return size * count;
}

static int progress(void *info, curl_off_t downloadTotal, curl_off_t downloaded, curl_off_t uploadTotal, curl_off_t uploaded)
{
    bodyBytes = _NSURLSessionUploadBodyBytes(current, uploaded);
    return 0;
}

// Sends one upload as the transport does: a multi handle, unpaused when the
// source is asked again.
static CURLcode send_upload(_NSURLSessionUpload *upload, const char *path, const char *method, char *reply)
{
    char url[256];
    snprintf(url, sizeof(url), "%s%s", base, path);
    current = upload;
    bodyBytes = 0;
    resume = 0;
    CURL *easy = curl_easy_init();
    reply[0] = '\0';
    curl_easy_setopt(easy, CURLOPT_URL, url);
    curl_easy_setopt(easy, CURLOPT_TIMEOUT, 10L);
    curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, collect);
    curl_easy_setopt(easy, CURLOPT_WRITEDATA, reply);
    curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, header);
    curl_easy_setopt(easy, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(easy, CURLOPT_XFERINFOFUNCTION, progress);
    const char *framing = _NSURLSessionUploadConfigure(upload, easy, curl_easy_setopt);
    struct curl_slist *headers = curl_slist_append(NULL, "Expect:");
    if (framing != NULL)
        headers = curl_slist_append(headers, framing);
    curl_easy_setopt(easy, CURLOPT_HTTPHEADER, headers);
    if (strcmp(method, "POST") != 0)
        curl_easy_setopt(easy, CURLOPT_CUSTOMREQUEST, method);

    CURLM *multi = curl_multi_init();
    curl_multi_add_handle(multi, easy);
    CURLcode code = CURLE_OK;
    int running = 1;
    while (running)
    {
        curl_multi_perform(multi, &running);
        if (running)
        {
            curl_multi_wait(multi, NULL, 0, 5, NULL);
            if (upload->waiting && !((Source *)upload->info)->stall)
            {
                upload->waiting = 0;
                resume = 1;
            }
            if (resume)
            {
                resume = 0;
                curl_easy_pause(easy, upload->waiting ? CURLPAUSE_SEND : CURLPAUSE_CONT);
            }
        }
    }
    int queued;
    CURLMsg *message = curl_multi_info_read(multi, &queued);
    if (message != NULL)
        code = message->data.result;
    curl_multi_remove_handle(multi, easy);
    curl_easy_cleanup(easy);
    curl_multi_cleanup(multi);
    curl_slist_free_all(headers);
    return code;
}

static void check(const char *name, const char *method, const char *text, long last, int64_t length,
    _NSURLSessionUploadFailure failure, const char *body)
{
    Source source = { .text = text, .last = last };
    _NSURLSessionUpload upload = { .read = readSource, .info = &source, .length = length };
    char reply[4001], expected[256];
    CURLcode code = send_upload(&upload, "/echo", method, reply);
    EXPECT(source.waits > 0, name);
    EXPECT(upload.failure == failure, name);
    if (failure != _NSURLSessionUploadSucceeding)
    {
        EXPECT(code == CURLE_ABORTED_BY_CALLBACK, name);
        return;
    }
    EXPECT(code == CURLE_OK, name);
    EXPECT(bodyBytes == (int64_t)strlen(body), name);
    snprintf(expected, sizeof(expected), "\"method\": \"%s\", \"body\": \"%s\"", method, body);
    EXPECT(strstr(reply, expected) != NULL, name);
    EXPECT((strstr(reply, "\"transfer-encoding\": \"chunked\"") != NULL) == (length < 0), name);
    if (length >= 0)
    {
        snprintf(expected, sizeof(expected), "\"content-length\": \"%lld\"", (long long)length);
        EXPECT(strstr(reply, expected) != NULL, name);
    }
}

// A newer libcurl stops at the declared length by itself and adds the chunked
// header to a POST; 7.64, which Darling has, does neither. So the callback is
// also driven directly.
static curl_read_callback readFunction;
static void *readData;

static CURLcode captureSetopt(CURL *easy, CURLoption option, ...)
{
    va_list arguments;
    va_start(arguments, option);
    if (option == CURLOPT_READFUNCTION)
        readFunction = va_arg(arguments, curl_read_callback);
    else if (option == CURLOPT_READDATA)
        readData = va_arg(arguments, void *);
    va_end(arguments);
    return CURLE_OK;
}

static void checkCallback(void)
{
    Source source = { .text = "streamed body", .ready = 1 };
    _NSURLSessionUpload upload = { .read = readSource, .info = &source, .length = 8 };
    EXPECT(_NSURLSessionUploadConfigure(&upload, NULL, captureSetopt) == NULL, "callback");
    char buffer[100];
    size_t total = 0, count;
    for (int i = 0; i < 100; i++)
    {
        count = readFunction(buffer, 1, sizeof(buffer), readData);
        if (count == 0)
            break;
        if (count != CURL_READFUNC_PAUSE)
            total += count;
    }
    EXPECT(total == 8 && source.offset == 8, "nothing is read past the length");

    upload.length = -1;
    const char *header = _NSURLSessionUploadConfigure(&upload, NULL, captureSetopt);
    EXPECT(header != NULL && strcmp(header, "Transfer-Encoding: chunked") == 0, "chunked header");
}

// A response that arrives while the upload waits for its source.
static void checkRejected(const char *path, int64_t length)
{
    Source source = { .text = "", .stall = 1 };
    _NSURLSessionUpload upload = { .read = readSource, .info = &source, .length = length };
    char reply[4001];
    CURLcode code = send_upload(&upload, path, "POST", reply);
    if (code != CURLE_OK)
        printf("%s, length %lld: %s\n", path, (long long)length, curl_easy_strerror(code));
    EXPECT(code == CURLE_OK, path);
    EXPECT(strcmp(reply, "rejected") == 0, path);

    upload.rejected = 0;
    upload.waiting = 1;
    EXPECT(!_NSURLSessionUploadResponseArrived(&upload, 200) && upload.waiting, "success keeps the pause");
    upload.waiting = 0;
    EXPECT(!_NSURLSessionUploadResponseArrived(&upload, 500), "nothing to unpause");
    EXPECT(upload.rejected, "an error status before the source stalls is kept");
}

int main(int argc, char **argv)
{
    if (argc != 2)
        return 2;
    base = argv[1];
    curl_global_init(CURL_GLOBAL_ALL);

    EXPECT(_NSURLSessionUploadParseLength("0") == 0, "length");
    EXPECT(_NSURLSessionUploadParseLength("1234") == 1234, "length");
    EXPECT(_NSURLSessionUploadParseLength(NULL) == -1, "length");
    EXPECT(_NSURLSessionUploadParseLength("") == -1, "length");
    EXPECT(_NSURLSessionUploadParseLength("-1") == -1, "length");
    EXPECT(_NSURLSessionUploadParseLength("12a") == -1, "length");
    EXPECT(_NSURLSessionUploadParseLength("99999999999999999999") == -1, "length");

    checkCallback();
    check("chunked", "POST", "streamed body", 0, -1, _NSURLSessionUploadSucceeding, "streamed body");
    check("chunked PUT", "PUT", "streamed body", 0, -1, _NSURLSessionUploadSucceeding, "streamed body");
    check("known length", "POST", "streamed body", 0, 13, _NSURLSessionUploadSucceeding, "streamed body");
    check("longer than its length", "PUT", "streamed body", 0, 8, _NSURLSessionUploadSucceeding, "streamed");
    check("ends early", "POST", "short", 0, 9, _NSURLSessionUploadEndedEarly, NULL);
    check("read error", "POST", "part", _NSURLSessionUploadSourceError, -1, _NSURLSessionUploadReadFailed, NULL);
    check("read error with length", "POST", "part", _NSURLSessionUploadSourceError, 9, _NSURLSessionUploadReadFailed, NULL);

    check("empty", "POST", "", 0, -1, _NSURLSessionUploadSucceeding, "");
    checkRejected("/reject", -1);
    checkRejected("/reject-close", -1);
    // libcurl 7.x, which Darling has, accepts a body that ends before its
    // declared length; 8.x fails the transfer.
    if (curl_version_info(CURLVERSION_NOW)->version_num < 0x080000)
        checkRejected("/reject-close", 9);

    printf(failures == 0 ? "PASS\n" : "%d failures\n", failures);
    return failures != 0;
}
