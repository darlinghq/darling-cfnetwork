// HTTP authentication of NSURLSession, src/URL/NSURLSessionHTTPAuth.c, and a
// stream body sent with it through src/URL/NSURLSessionUploadStream.c, to
// tests/urlsession-test-server.py. Runs on the host:
//
//   cc -O2 -Iprivate_include/CFNetwork tests/nsurlsession-http-auth.c src/URL/NSURLSessionHTTPAuth.c src/URL/NSURLSessionUploadStream.c -lcurl -o http-auth
//   python3 tests/urlsession-test-server.py 8804 &
//   python3 tests/urlsession-test-server.py 8805 &
//   ./http-auth 8804 8805

#include "NSURLSessionHTTPAuth.h"
#include "NSURLSessionUploadStream.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define EXPECT(condition, name) \
    do { if (!(condition)) { printf("FAIL: %s: %s\n", name, #condition); failures++; } } while (0)

// expected: "B:realm" and "D:realm" joined by spaces.
static void parses(const char *value, const char *expected)
{
    _NSURLSessionAuthChallenge challenges[4];
    size_t count = _NSURLSessionAuthParse(value, challenges, 4);
    char got[1200] = "";
    for (size_t i = 0; i < count; i++)
        sprintf(got + strlen(got), "%s%c:%s", i != 0 ? " " : "",
            challenges[i].method == _NSURLSessionAuthDigest ? 'D' : 'B', challenges[i].realm);
    if (strcmp(got, expected) != 0)
    {
        printf("FAIL: parsing %s: got \"%s\", expected \"%s\"\n", value != NULL ? value : "NULL", got, expected);
        failures++;
    }
}

static void parsing(void)
{
    parses(NULL, "");
    parses("", "");
    parses("Basic realm=\"a\"", "B:a");
    parses("basic REALM=a", "B:a");
    parses("Basic", "B:");
    parses("Basic realm=\"a \\\"b\\\", c=d\"", "B:a \"b\", c=d");
    parses("Basic realm=\"a\", Digest realm=\"b\", nonce=\"n\"", "D:b B:a");
    parses("Digest realm=\"a\", nonce=\"n\", algorithm=SHA-256, Digest realm=\"a\", nonce=\"n\", algorithm=MD5", "D:a");
    parses("Basic realm=\"a\", Basic realm=\"b\"", "B:a B:b");
    parses("Basic realm=\"a\", Basic realm=\"a\"", "B:a");
    parses("Basic realm=\"caf\xc3\xa9\"", "B:caf\xc3\xa9");
    parses("Basic realm=\"caf\xe9\"", "B:caf\xe9");
    parses("Digest realm=\"a\", nonce=\"n\", algorithm=SHA-512-256, Digest realm=\"a\", nonce=\"n\", algorithm=MD5, Basic realm=\"b\"", "B:b");
    parses("Digest realm=\"a\", Digest realm=\"a\", nonce=\"n\"", "");
    parses("Digest realm=\"a\", nonce=\"n\", Digest realm=\"c\", nonce=\"n\"", "D:a");
    parses("Digest realm=\"a\"", "");
    parses("Digest realm=\"a\", nonce=\"n\", algorithm=SHA-512-256", "");
    parses("Digest realm=\"a\", nonce=\"n\", algorithm=md5-sess", "D:a");
    parses("Negotiate abc==, Basic realm=\"a\"", "B:a");
    parses("Negotiate, NTLM", "");
    parses("Newauth realm=\"apps\", type=1, title=\"Login to \\\"apps\\\"\", Basic realm=\"simple\"", "B:simple");
    parses("Bearer realm=\"x\"", "");
    parses(",, Basic realm=\"a\" ,", "B:a");
    parses("Basic realm=\"unterminated", "B:unterminated");
    parses("Basic realm=", "B:");

    char value[600];
    snprintf(value, sizeof(value), "Basic realm=\"%0300d\"", 0);
    parses(value, "");

    _NSURLSessionAuthChallenge one[2] = { { 0, "" }, { 0, "guard" } };
    EXPECT(_NSURLSessionAuthParse("Basic realm=a, Digest realm=b, nonce=n", one, 1) == 1 && strcmp(one[1].realm, "guard") == 0, "max");
}

static void usable(void)
{
    EXPECT(_NSURLSessionAuthUsable(_NSURLSessionAuthBasic, "user", ""), "empty password");
    EXPECT(!_NSURLSessionAuthUsable(_NSURLSessionAuthBasic, NULL, "p"), "no user");
    EXPECT(!_NSURLSessionAuthUsable(_NSURLSessionAuthBasic, "u", NULL), "no password");
    EXPECT(!_NSURLSessionAuthUsable(_NSURLSessionAuthBasic, "a:b", "p"), "colon in a Basic user name");
    EXPECT(_NSURLSessionAuthUsable(_NSURLSessionAuthDigest, "a:b", "p:q"), "colon with Digest");
    EXPECT(!_NSURLSessionAuthUsable(_NSURLSessionAuthDigest, "u\r\nX: y", "p"), "line break in a user name");
}

typedef struct {
    const char *text;
    size_t offset;
} Source;

static long readSource(void *info, char *buffer, size_t length)
{
    Source *source = info;
    size_t left = strlen(source->text) - source->offset;
    if (length > left)
        length = left;
    memcpy(buffer, source->text + source->offset, length);
    source->offset += length;
    return (long)length;
}

static _NSURLSessionUpload *current;
static int expectsDigest;

static size_t header(char *bytes, size_t size, size_t count, void *info)
{
    int status;
    if (sscanf(bytes, "HTTP/1.1 %d", &status) == 1 && status >= 200 &&
        !_NSURLSessionAuthIsDigestRound(&expectsDigest, status) && current != NULL)
        _NSURLSessionUploadResponseArrived(current, status);
    return size * count;
}

static size_t collect(char *bytes, size_t size, size_t count, void *info)
{
    strncat(info, bytes, size * count < 4000 - strlen(info) ? size * count : 4000 - strlen(info));
    return size * count;
}

// One transfer as the transport makes it. The credential was asked for by
// 127.0.0.1:asked. length: -2 for a GET, otherwise a POST of "streamed body"
// from a stream, with that length (-1: chunked). Returns the status.
static long transfer(int port, const char *path, _NSURLSessionAuthMethod method, const char *password,
    int asked, long length, char *reply)
{
    char url[256];
    snprintf(url, sizeof(url), "http://127.0.0.1:%d%s", port, path);
    reply[0] = '\0';
    CURL *easy = curl_easy_init();
    curl_easy_setopt(easy, CURLOPT_URL, url);
    curl_easy_setopt(easy, CURLOPT_TIMEOUT, 10L);
    curl_easy_setopt(easy, CURLOPT_PROXY, "");
    curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, collect);
    curl_easy_setopt(easy, CURLOPT_WRITEDATA, reply);
    curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, header);
    int attached = method != 0 && _NSURLSessionAuthApply(easy, curl_easy_setopt, method, "user", password,
        (_NSURLSessionAuthOrigin){ "http", "127.0.0.1", asked }, (_NSURLSessionAuthOrigin){ "HTTP", "127.0.0.1", port });
    expectsDigest = attached && method == _NSURLSessionAuthDigest;

    Source source = { .text = "streamed body" };
    _NSURLSessionUpload upload = { .read = readSource, .info = &source, .length = length };
    struct curl_slist *headers = curl_slist_append(NULL, "Expect:");
    current = NULL;
    if (length != -2)
    {
        current = &upload;
        const char *framing = _NSURLSessionUploadConfigure(&upload, easy, curl_easy_setopt);
        if (framing != NULL)
            headers = curl_slist_append(headers, framing);
    }
    curl_easy_setopt(easy, CURLOPT_HTTPHEADER, headers);
    CURLcode code = curl_easy_perform(easy);
    long status = 0;
    if (code == CURLE_OK)
        curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &status);
    else
        printf("%s: %s\n", path, curl_easy_strerror(code));
    curl_easy_cleanup(easy);
    curl_slist_free_all(headers);
    return status;
}

int main(int argc, char **argv)
{
    if (argc != 3)
        return 2;
    int port = atoi(argv[1]), other = atoi(argv[2]);
    curl_global_init(CURL_GLOBAL_ALL);
    parsing();
    usable();

    char reply[4001];
    const char *basic = "/auth", *md5 = "/auth?scheme=digest", *sha = "/auth?scheme=digest&algorithm=SHA-256";
    EXPECT(transfer(port, basic, 0, "secret", port, -2, reply) == 401, "no credential");
    EXPECT(transfer(port, basic, _NSURLSessionAuthBasic, "secret", port, -2, reply) == 200, "Basic");
    EXPECT(transfer(port, basic, _NSURLSessionAuthBasic, "wrong", port, -2, reply) == 401, "wrong password");
    EXPECT(transfer(port, md5, _NSURLSessionAuthDigest, "secret", port, -2, reply) == 200, "Digest MD5");
    EXPECT(transfer(port, sha, _NSURLSessionAuthDigest, "secret", port, -2, reply) == 200, "Digest SHA-256");
    EXPECT(transfer(port, md5, _NSURLSessionAuthDigest, "wrong", port, -2, reply) == 401, "wrong Digest password");
    EXPECT(transfer(port, "/auth?scheme=digest&realm=caf%C3%A9", _NSURLSessionAuthDigest, "secret", port, -2, reply) == 200,
        "Digest with a UTF-8 realm");
    EXPECT(transfer(port, md5, _NSURLSessionAuthBasic, "secret", port, -2, reply) == 401, "Basic is not sent as Digest");
    EXPECT(transfer(port, basic, _NSURLSessionAuthDigest, "secret", port, -2, reply) == 401, "Digest never turns into Basic");

    // Sent again with a new stream, as after a challenge.
    const long lengths[] = { 13, -1 };
    for (int i = 0; i < 2; i++)
    {
        EXPECT(transfer(port, basic, _NSURLSessionAuthBasic, "secret", port, lengths[i], reply) == 200 &&
            strcmp(reply, "authenticated streamed body") == 0, "Basic upload");
        EXPECT(transfer(port, md5, _NSURLSessionAuthDigest, "secret", port, lengths[i], reply) == 200 &&
            strstr(reply, "authenticated streamed body") != NULL, "Digest upload");
    }

    EXPECT(transfer(other, "/echo", _NSURLSessionAuthBasic, "secret", port, -2, reply) == 200 &&
        strstr(reply, "authorization") == NULL, "credentials stay with their port");
    EXPECT(transfer(port, "/echo", _NSURLSessionAuthBasic, "secret", port, -2, reply) == 200 &&
        strstr(reply, "authorization") != NULL, "and go to it");
    const _NSURLSessionAuthOrigin asked = { "https", "a.example", 443 };
    const _NSURLSessionAuthOrigin elsewhere[] = { { "http", "a.example", 443 }, { "https", "b.example", 443 },
        { "https", "a.example.b.example", 443 }, { "https", "a.example", 444 }, { "https", NULL, 443 } };
    CURL *easy = curl_easy_init();
    for (size_t i = 0; i < sizeof(elsewhere) / sizeof(elsewhere[0]); i++)
        EXPECT(!_NSURLSessionAuthApply(easy, curl_easy_setopt, _NSURLSessionAuthBasic, "u", "p", asked, elsewhere[i]), "another origin");
    curl_easy_cleanup(easy);

    int expected = 1;
    EXPECT(!_NSURLSessionAuthIsDigestRound(&expected, 200) && expected, "not a challenge");
    EXPECT(!_NSURLSessionAuthIsDigestRound(&expected, 407) && expected, "a proxy challenge");
    EXPECT(_NSURLSessionAuthIsDigestRound(&expected, 401) && !expected, "the first 401");
    EXPECT(!_NSURLSessionAuthIsDigestRound(&expected, 401), "the second is the answer");

    printf(failures == 0 ? "PASS\n" : "%d failures\n", failures);
    return failures != 0;
}
