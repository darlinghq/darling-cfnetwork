//
//  NSURLSessionTLS.c
//  CFNetwork
//

#include "NSURLSessionTLS.h"

static uint16_t minimumOf(_NSURLSessionTLSVersions versions)
{
    return versions.minimum > versions.legacyMinimum ? versions.minimum : versions.legacyMinimum;
}

int _NSURLSessionTLSIsRefusal(CURLcode code, _NSURLSessionTLSVersions versions)
{
    // libcurl's OpenSSL backend built without TLS 1.3 says this.
    return code == CURLE_NOT_BUILT_IN && minimumOf(versions) == 0x0304;
}

CURLcode _NSURLSessionTLSConfigure(CURL *easy, CURLcode (*setopt)(CURL *, CURLoption, ...),
    CURLcode (*getinfo)(CURL *, CURLINFO, ...), _NSURLSessionTLSVersions versions)
{
    // libcurl's defaults, set so that they stay on.
    setopt(easy, CURLOPT_SSL_VERIFYPEER, 1L);
    setopt(easy, CURLOPT_SSL_VERIFYHOST, 2L);

    uint16_t minimum = minimumOf(versions);
    uint16_t maximum = versions.maximum;
    if (maximum == _NSURLSessionTLSUnset || (versions.legacyMaximum != _NSURLSessionTLSUnset && versions.legacyMaximum < maximum))
        maximum = versions.legacyMaximum;

    if (versions.legacyMaximum == _NSURLSessionTLSUnsupported)
        return CURLE_SSL_CONNECT_ERROR;
    if (minimum == 0x0304)
    {
        // Names the backend without a connection, and settles it.
        struct curl_tlssessioninfo *session = NULL;
        if (getinfo(easy, CURLINFO_TLS_SSL_PTR, &session) != CURLE_OK || session == NULL ||
            session->backend == CURLSSLBACKEND_SECURETRANSPORT)
            return CURLE_SSL_CONNECT_ERROR;
    }

    long value = CURL_SSLVERSION_DEFAULT;
    if (minimum > 0x0304)
        return CURLE_SSL_CONNECT_ERROR;
    else if (minimum == 0x0304)
        value = CURL_SSLVERSION_TLSv1_3;
    else if (minimum == 0x0303)
        value = CURL_SSLVERSION_TLSv1_2;
    else if (minimum == 0x0302)
        value = CURL_SSLVERSION_TLSv1_1;
    else if (minimum == 0x0301)
        value = CURL_SSLVERSION_TLSv1_0;

    // A maximum of 1.3 or more is left out: a libcurl built without 1.3 fails
    // every connection that asks for it by name.
    if (maximum == 0x0303)
        value |= CURL_SSLVERSION_MAX_TLSv1_2;
    else if (maximum == 0x0302)
        value |= CURL_SSLVERSION_MAX_TLSv1_1;
    else if (maximum == 0x0301)
        value |= CURL_SSLVERSION_MAX_TLSv1_0;
    else if (maximum != _NSURLSessionTLSUnset && maximum < 0x0301)
        return CURLE_SSL_CONNECT_ERROR;

    if (value == CURL_SSLVERSION_DEFAULT)
        return CURLE_OK;
    return setopt(easy, CURLOPT_SSLVERSION, value);
}
