// The TLS settings of NSURLSession, src/URL/NSURLSessionTLS.c, on libcurl
// handles. Runs on the host:
//
//   cc -O2 -Iprivate_include/CFNetwork tests/nsurlsession-tls-versions.c src/URL/NSURLSessionTLS.c -lcurl -o tls-versions
//   python3 tests/make-test-certs.py certs
//   python3 tests/urlsession-test-server.py 8801 certs/valid.pem certs/valid.key 1.2 &
//   python3 tests/urlsession-test-server.py 8802 certs/valid.pem certs/valid.key 1.3 &
//   python3 tests/urlsession-test-server.py 8803 certs/wronghost.pem certs/wronghost.key &
//   ./tls-versions certs/valid.pem certs/wronghost.pem 8801 8802 8803

#include "NSURLSessionTLS.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define EXPECT(condition, name) \
    do { if (!(condition)) { printf("FAIL: %s: %s\n", name, #condition); failures++; } } while (0)

static long asked, peer, host;

static int backend, backendAsked;

static CURLcode backendInfo(CURL *easy, CURLINFO info, ...)
{
    static struct curl_tlssessioninfo session;
    va_list arguments;
    va_start(arguments, info);
    struct curl_tlssessioninfo **out = va_arg(arguments, struct curl_tlssessioninfo **);
    va_end(arguments);
    backendAsked = info == CURLINFO_TLS_SSL_PTR;
    session.backend = (curl_sslbackend)backend;
    *out = &session;
    return CURLE_OK;
}

static CURLcode capture(CURL *easy, CURLoption option, ...)
{
    va_list arguments;
    va_start(arguments, option);
    long value = va_arg(arguments, long);
    va_end(arguments);
    if (option == CURLOPT_SSLVERSION)
        asked = value;
    else if (option == CURLOPT_SSL_VERIFYPEER)
        peer = value;
    else if (option == CURLOPT_SSL_VERIFYHOST)
        host = value;
    return CURLE_OK;
}

// expected: the CURLOPT_SSLVERSION value, 0 if it is not to be set, -1 for an error.
static void option(const char *name, uint16_t minimum, uint16_t legacyMinimum, uint16_t maximum,
    uint16_t legacyMaximum, long expected)
{
    asked = peer = host = 0;
    CURLcode code = _NSURLSessionTLSConfigure(NULL, capture, backendInfo,
        (_NSURLSessionTLSVersions){ minimum, legacyMinimum, maximum, legacyMaximum });
    EXPECT(peer == 1 && host == 2, name);
    if (expected < 0)
        EXPECT(code != CURLE_OK, name);
    else
        EXPECT(code == CURLE_OK && asked == expected, name);
}

static size_t discard(char *bytes, size_t size, size_t count, void *info)
{
    return size * count;
}

static CURLcode get(int port, const char *certificate, uint16_t minimum, uint16_t maximum)
{
    char url[64];
    snprintf(url, sizeof(url), "https://127.0.0.1:%d/text", port);
    CURL *easy = curl_easy_init();
    curl_easy_setopt(easy, CURLOPT_URL, url);
    curl_easy_setopt(easy, CURLOPT_TIMEOUT, 10L);
    curl_easy_setopt(easy, CURLOPT_PROXY, "");
    curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, discard);
    if (certificate != NULL)
        curl_easy_setopt(easy, CURLOPT_CAINFO, certificate);
    CURLcode code = _NSURLSessionTLSConfigure(easy, curl_easy_setopt, curl_easy_getinfo,
        (_NSURLSessionTLSVersions){ .minimum = minimum, .maximum = maximum });
    if (code == CURLE_OK)
        code = curl_easy_perform(easy);
    curl_easy_cleanup(easy);
    return code;
}

int main(int argc, char **argv)
{
    if (argc != 6)
        return 2;
    curl_global_init(CURL_GLOBAL_ALL);

    backend = CURLSSLBACKEND_OPENSSL;
    option("unset", 0, 0, 0, 0, 0);
    option("minimum 1.0", 0x0301, 0, 0, 0, CURL_SSLVERSION_TLSv1_0);
    option("minimum 1.1", 0x0302, 0, 0, 0, CURL_SSLVERSION_TLSv1_1);
    option("minimum 1.2", 0x0303, 0, 0, 0, CURL_SSLVERSION_TLSv1_2);
    option("minimum 1.3", 0x0304, 0, 0, 0, CURL_SSLVERSION_TLSv1_3);
    option("legacy minimum", 0, 0x0303, 0, 0, CURL_SSLVERSION_TLSv1_2);
    option("the higher minimum", 0x0301, 0x0303, 0, 0, CURL_SSLVERSION_TLSv1_2);
    option("the higher minimum, the other way", 0x0303, 0x0301, 0, 0, CURL_SSLVERSION_TLSv1_2);
    option("SSL 3 as minimum", 0, 0x0300, 0, 0, 0);
    option("unknown minimum", 0, _NSURLSessionTLSUnsupported, 0, 0, -1);
    option("unknown minimum beside a known one", 0x0303, _NSURLSessionTLSUnsupported, 0, 0, -1);
    option("minimum above 1.3", 0x0305, 0, 0, 0, -1);
    option("maximum 1.0", 0, 0, 0x0301, 0, CURL_SSLVERSION_MAX_TLSv1_0);
    option("maximum 1.1", 0, 0, 0x0302, 0, CURL_SSLVERSION_MAX_TLSv1_1);
    option("maximum 1.2", 0, 0, 0x0303, 0, CURL_SSLVERSION_MAX_TLSv1_2);
    option("maximum 1.3 is not asked for by name", 0, 0, 0x0304, 0, 0);
    option("maximum above 1.3", 0, 0, 0x0305, 0, 0);
    option("legacy maximum", 0, 0, 0, 0x0303, CURL_SSLVERSION_MAX_TLSv1_2);
    option("the lower maximum", 0, 0, 0x0304, 0x0303, CURL_SSLVERSION_MAX_TLSv1_2);
    option("the lower maximum, the other way", 0, 0, 0x0302, 0x0303, CURL_SSLVERSION_MAX_TLSv1_1);
    option("maximum below every TLS version", 0, 0, 0, 0x0300, -1);
    option("both", 0x0303, 0, 0x0303, 0, CURL_SSLVERSION_TLSv1_2 | CURL_SSLVERSION_MAX_TLSv1_2);

    option("unknown legacy maximum", 0, 0, 0, _NSURLSessionTLSUnsupported, -1);
    option("unknown legacy maximum beside a known one", 0, 0, 0x0303, _NSURLSessionTLSUnsupported, -1);

    backend = CURLSSLBACKEND_SECURETRANSPORT;
    option("SecureTransport, minimum 1.3", 0x0304, 0, 0, 0, -1);
    EXPECT(backendAsked && asked == 0, "SecureTransport, minimum 1.3");
    option("SecureTransport, legacy minimum 1.3", 0, 0x0304, 0, 0, -1);
    option("SecureTransport, minimum 1.2", 0x0303, 0, 0, 0, CURL_SSLVERSION_TLSv1_2);
    backend = CURLSSLBACKEND_OPENSSL;

    _NSURLSessionTLSVersions required = { .minimum = 0x0304 }, other = { .minimum = 0x0303 };
    EXPECT(_NSURLSessionTLSIsRefusal(CURLE_NOT_BUILT_IN, required), "no TLS 1.3");
    EXPECT(!_NSURLSessionTLSIsRefusal(CURLE_NOT_BUILT_IN, other), "something else is not built in");
    EXPECT(!_NSURLSessionTLSIsRefusal(CURLE_COULDNT_CONNECT, required), "another failure");

    const char *valid = argv[1], *wrongHost = argv[2];
    int only12 = atoi(argv[3]), only13 = atoi(argv[4]), wrong = atoi(argv[5]);
    EXPECT(get(only12, valid, 0, 0) == CURLE_OK, "unset, 1.2 server");
    EXPECT(get(only13, valid, 0, 0) == CURLE_OK, "unset, 1.3 server");
    EXPECT(get(only12, valid, 0x0303, 0) == CURLE_OK, "minimum 1.2, 1.2 server");
    EXPECT(get(only12, valid, 0x0304, 0) != CURLE_OK, "a minimum of 1.3 is not lowered");
    EXPECT(get(only13, valid, 0x0304, 0) == CURLE_OK, "minimum 1.3, 1.3 server");
    EXPECT(get(only12, valid, 0, 0x0304) == CURLE_OK, "maximum 1.3, 1.2 server");
    EXPECT(get(only13, valid, 0, 0x0304) == CURLE_OK, "maximum 1.3, 1.3 server");
    EXPECT(get(only13, valid, 0, 0x0303) != CURLE_OK, "a maximum of 1.2 is kept");
    EXPECT(get(only12, valid, 0x0304, 0x0303) != CURLE_OK, "minimum above maximum");
    EXPECT(get(only12, NULL, 0x0303, 0) == CURLE_PEER_FAILED_VERIFICATION, "verification stays on: unknown issuer");
    EXPECT(get(wrong, wrongHost, 0, 0) == CURLE_PEER_FAILED_VERIFICATION, "verification stays on: wrong host");

    printf(failures == 0 ? "PASS\n" : "%d failures\n", failures);
    return failures != 0;
}
