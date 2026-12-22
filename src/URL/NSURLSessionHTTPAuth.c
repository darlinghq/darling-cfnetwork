//
//  NSURLSessionHTTPAuth.c
//  CFNetwork
//

#include "NSURLSessionHTTPAuth.h"
#include <string.h>
#include <strings.h>

// tchar of RFC 7230 3.2.6.
static int isTokenCharacter(char c)
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
        (c != '\0' && strchr("!#$%&'*+-.^_`|~", c) != NULL);
}

static const char *skipSpace(const char *p)
{
    while (*p == ' ' || *p == '\t')
        p++;
    return p;
}

static size_t tokenLength(const char *p)
{
    size_t length = 0;
    while (isTokenCharacter(p[length]))
        length++;
    return length;
}

static int isWord(const char *p, size_t length, const char *word)
{
    return strlen(word) == length && strncasecmp(p, word, length) == 0;
}

// Reads a token or a quoted-string into out, and returns where it ends. *fits is
// cleared if it is longer than out.
static const char *readValue(const char *p, char *out, size_t size, int *fits)
{
    size_t length = 0;
    int quoted = *p == '"';
    if (quoted)
        p++;
    while (quoted ? *p != '\0' && *p != '"' : isTokenCharacter(*p))
    {
        if (quoted && *p == '\\' && p[1] != '\0')
            p++;
        if (length + 1 < size)
            out[length++] = *p;
        else
            *fits = 0;
        p++;
    }
    if (quoted && *p == '"')
        p++;
    out[length] = '\0';
    return p;
}

// The challenge being read.
typedef struct {
    _NSURLSessionAuthMethod method; // 0 for other schemes
    char realm[256];
    int nonce;
    int usable;
} Pending;

static size_t add(const Pending *pending, _NSURLSessionAuthChallenge *challenges, size_t count, size_t max,
    int *digestSeen)
{
    // libcurl answers the first Digest challenge of a response, and no other.
    if (pending->method == _NSURLSessionAuthDigest)
    {
        if (*digestSeen)
            return count;
        *digestSeen = 1;
    }
    if (pending->method == 0 || !pending->usable ||
        (pending->method == _NSURLSessionAuthDigest && !pending->nonce))
        return count;
    size_t index = 0;
    for (; index < count; index++)
    {
        if (challenges[index].method == pending->method && strcmp(challenges[index].realm, pending->realm) == 0)
            return count;
    }
    if (count == max)
        return count;
    // Digest first: it does not send the password.
    index = count;
    while (index > 0 && challenges[index - 1].method < pending->method)
    {
        challenges[index] = challenges[index - 1];
        index--;
    }
    challenges[index].method = pending->method;
    strcpy(challenges[index].realm, pending->realm);
    return count + 1;
}

size_t _NSURLSessionAuthParse(const char *value, _NSURLSessionAuthChallenge *challenges, size_t max)
{
    size_t count = 0;
    int digestSeen = 0;
    Pending pending = { 0 };
    const char *p = value != NULL ? value : "";
    for (;;)
    {
        p = skipSpace(p);
        while (*p == ',')
            p = skipSpace(p + 1);
        size_t length = tokenLength(p);
        if (length == 0)
            break;
        const char *after = skipSpace(p + length);
        if (*after == '=')
        {
            // A parameter of the challenge.
            char text[256];
            int fits = 1;
            const char *name = p;
            p = readValue(skipSpace(after + 1), text, sizeof(text), &fits);
            if (isWord(name, length, "realm"))
            {
                pending.usable &= fits;
                strcpy(pending.realm, text);
            }
            else if (isWord(name, length, "nonce"))
            {
                pending.nonce = 1;
            }
            else if (isWord(name, length, "algorithm"))
            {
                pending.usable &= strcasecmp(text, "MD5") == 0 || strcasecmp(text, "MD5-sess") == 0 ||
                    strcasecmp(text, "SHA-256") == 0 || strcasecmp(text, "SHA-256-sess") == 0;
            }
            continue;
        }
        // The next challenge.
        count = add(&pending, challenges, count, max, &digestSeen);
        memset(&pending, 0, sizeof(pending));
        pending.usable = 1;
        if (isWord(p, length, "Basic"))
            pending.method = _NSURLSessionAuthBasic;
        else if (isWord(p, length, "Digest"))
            pending.method = _NSURLSessionAuthDigest;
        p = after;
        // A token68, as in "Negotiate abc==", is not a parameter.
        size_t blob = 0;
        while (isTokenCharacter(p[blob]) || p[blob] == '/')
            blob++;
        const char *end = p + blob;
        while (*end == '=')
            end++;
        end = skipSpace(end);
        if (blob != 0 && (*end == ',' || *end == '\0'))
            p = end;
    }
    return add(&pending, challenges, count, max, &digestSeen);
}

int _NSURLSessionAuthUsable(_NSURLSessionAuthMethod method, const char *user, const char *password)
{
    if (user == NULL || password == NULL)
        return 0;
    // libcurl copies a Digest user name into the header as it is, and a Basic
    // one ends at its first colon (RFC 7617 2).
    for (const char *p = user; *p != '\0'; p++)
    {
        if ((unsigned char)*p < ' ' || *p == 0x7f || (method == _NSURLSessionAuthBasic && *p == ':'))
            return 0;
    }
    return 1;
}

int _NSURLSessionAuthApply(CURL *easy, CURLcode (*setopt)(CURL *, CURLoption, ...),
    _NSURLSessionAuthMethod method, const char *user, const char *password,
    _NSURLSessionAuthOrigin asked, _NSURLSessionAuthOrigin target)
{
    if (!_NSURLSessionAuthUsable(method, user, password) ||
        asked.scheme == NULL || asked.host == NULL || target.scheme == NULL || target.host == NULL ||
        strcasecmp(asked.scheme, target.scheme) != 0 || strcasecmp(asked.host, target.host) != 0 ||
        asked.port != target.port)
        return 0;
    setopt(easy, CURLOPT_HTTPAUTH, method == _NSURLSessionAuthDigest ? (long)CURLAUTH_DIGEST : (long)CURLAUTH_BASIC);
    setopt(easy, CURLOPT_USERNAME, user);
    setopt(easy, CURLOPT_PASSWORD, password);
    return 1;
}

int _NSURLSessionAuthIsDigestRound(int *expected, long status)
{
    if (!*expected || status != 401)
        return 0;
    *expected = 0;
    return 1;
}
