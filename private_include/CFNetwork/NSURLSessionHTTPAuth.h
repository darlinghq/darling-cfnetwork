//
//  NSURLSessionHTTPAuth.h
//  CFNetwork
//
//  HTTP Basic and Digest authentication of NSURLSession transfers: reading the
//  challenges of a response, and giving libcurl the credential.
//

#ifndef _NSURLSESSIONHTTPAUTH_H
#define _NSURLSESSIONHTTPAUTH_H

#include <curl/curl.h>
#include <stddef.h>

typedef enum {
    _NSURLSessionAuthBasic = 1,
    _NSURLSessionAuthDigest,
} _NSURLSessionAuthMethod;

typedef struct {
    _NSURLSessionAuthMethod method;
    char realm[256]; // empty if the challenge names none
} _NSURLSessionAuthChallenge;

// Where a credential was asked for.
typedef struct {
    const char *scheme;
    const char *host;
    long port;
} _NSURLSessionAuthOrigin;

// Writes to challenges the Basic and Digest challenges of the value of a
// WWW-Authenticate field (RFC 7235 4.1; several fields joined by commas), at
// most one of each method and realm, Digest before Basic. Only the first Digest
// challenge is one, and only if libcurl can answer it. Returns how many were written.
size_t _NSURLSessionAuthParse(const char *value, _NSURLSessionAuthChallenge *challenges, size_t max);

// Whether libcurl can send the user name and password as they are.
int _NSURLSessionAuthUsable(_NSURLSessionAuthMethod method, const char *user, const char *password);

// Gives easy the credential if its request goes to the origin that asked for
// it, and says whether it did.
int _NSURLSessionAuthApply(CURL *easy, CURLcode (*setopt)(CURL *, CURLoption, ...),
    _NSURLSessionAuthMethod method, const char *user, const char *password,
    _NSURLSessionAuthOrigin asked, _NSURLSessionAuthOrigin target);

// libcurl answers the first 401 of a Digest transfer itself. Says whether a
// response with status is that one; *expected, set for such a transfer, is
// cleared by it.
int _NSURLSessionAuthIsDigestRound(int *expected, long status);

#endif
