#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern CFStringRef _CFEncodeBase64(CFAllocatorRef allocator, CFDataRef inputData);
extern CFDataRef _CFDecodeBase64(CFAllocatorRef allocator, CFStringRef str);

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; fprintf(stderr, "FAIL line %d: ", __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static void *custom_alloc(CFIndex size, CFOptionFlags hint, void *info) {
    (void)hint; (void)info;
    return malloc((size_t)size);
}
static void custom_dealloc(void *ptr, void *info) {
    (void)info;
    free(ptr);
}

static void check_roundtrip(const uint8_t *bytes, size_t len, const char *expected_b64) {
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, bytes, (CFIndex)len);
    CFStringRef enc = _CFEncodeBase64(kCFAllocatorDefault, data);
    CHECK(enc != NULL, "encode returned NULL for len=%zu", len);
    if (enc != NULL) {
        CFStringRef exp = CFStringCreateWithCString(kCFAllocatorDefault, expected_b64, kCFStringEncodingASCII);
        CHECK(CFEqual(enc, exp), "encode mismatch for len=%zu", len);
        CFRelease(exp);

        if (len > 0) {
            CFDataRef dec = _CFDecodeBase64(kCFAllocatorDefault, enc);
            CHECK(dec != NULL && CFEqual(dec, data), "decode roundtrip failed for len=%zu", len);
            if (dec != NULL) CFRelease(dec);
        }
        CFRelease(enc);
    }
    CFRelease(data);
}

int main(void) {
    // Empty, 1-byte, 2-byte, 3-byte padding
    check_roundtrip((const uint8_t *)"", 0, "");
    check_roundtrip((const uint8_t *)"f", 1, "Zg==");
    check_roundtrip((const uint8_t *)"fo", 2, "Zm8=");
    check_roundtrip((const uint8_t *)"foo", 3, "Zm9v");

    // Empty CFDataRef with custom allocator
    CFAllocatorContext ctx = { 0, NULL, NULL, NULL, NULL, custom_alloc, NULL, custom_dealloc, NULL };
    CFAllocatorRef customAlloc = CFAllocatorCreate(kCFAllocatorDefault, &ctx);
    CFDataRef emptyCustom = CFDataCreate(customAlloc, (const UInt8 *)"", 0);
    CFStringRef emptyEnc = _CFEncodeBase64(customAlloc, emptyCustom);
    CHECK(emptyEnc != NULL && CFStringGetLength(emptyEnc) == 0, "empty encode with custom allocator failed");
    if (emptyEnc != NULL) CFRelease(emptyEnc);
    CFRelease(emptyCustom);
    CFRelease(customAlloc);

    // Embedded NULs in binary payload
    const uint8_t nul_bytes[] = { 'a', '\0', 'b', '\0', 'c' };
    check_roundtrip(nul_bytes, sizeof(nul_bytes), "YQBiAGM=");

    // Whitespace ignored in decode
    CFStringRef ws = CFSTR(" Z m 8 = \r\n");
    CFDataRef ws_dec = _CFDecodeBase64(kCFAllocatorDefault, ws);
    CHECK(ws_dec != NULL && CFDataGetLength(ws_dec) == 2 &&
          memcmp(CFDataGetBytePtr(ws_dec), "fo", 2) == 0, "whitespace decode failed");
    if (ws_dec != NULL) CFRelease(ws_dec);

    // Non-ASCII suffix and embedded NUL inside input CFStringRef
    const uint8_t non_ascii_utf8[] = { 'Z', 'm', '9', 'v', 0xC3, 0xA9 }; // "Zm9v\u00e9"
    CFStringRef nonAscii = CFStringCreateWithBytes(kCFAllocatorDefault, non_ascii_utf8, sizeof(non_ascii_utf8), kCFStringEncodingUTF8, FALSE);
    CFStringRef embeddedNul = CFStringCreateWithBytes(kCFAllocatorDefault, (const UInt8 *)"Zm\0v", 4, kCFStringEncodingASCII, FALSE);

    // Invalid inputs return NULL
    const CFStringRef bad[] = {
        CFSTR(""),
        CFSTR("   \r\n\t"),
        CFSTR("a"),         // 1 mod 4
        CFSTR("abc"),       // 3 mod 4
        CFSTR("abcde"),     // 1 mod 4 (>4 chars)
        CFSTR("===="),      // all padding
        CFSTR("a==="),      // 3 padding chars
        CFSTR("ab=d"),      // '=' not at end
        CFSTR("ab=cdefg"),  // '=' in non-final quantum
        CFSTR("ab$d"),      // invalid char
        CFSTR("Zh=="),      // non-zero unused pad bits (pad == 2)
        CFSTR("Zm9="),      // non-zero unused pad bits (pad == 1)
        CFSTR("Zm\v9v"),    // '\v' is not whitespace in cuEnc64
        nonAscii,
        embeddedNul,
        NULL,
    };
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
        CHECK(_CFDecodeBase64(kCFAllocatorDefault, bad[i]) == NULL, "bad input %zu should return NULL", i);
    }
    CFRelease(nonAscii);
    CFRelease(embeddedNul);
    CHECK(_CFEncodeBase64(kCFAllocatorDefault, NULL) == NULL, "encode NULL should return NULL");

    // Long (>1024 bytes) credential round-trip
    uint8_t big[1500];
    for (size_t i = 0; i < sizeof(big); i++) big[i] = (uint8_t)(i & 0xFF);
    CFDataRef bigData = CFDataCreate(kCFAllocatorDefault, big, sizeof(big));
    CFStringRef bigEnc = _CFEncodeBase64(kCFAllocatorDefault, bigData);
    CHECK(bigEnc != NULL && CFStringGetLength(bigEnc) == 2000, "long encode length");
    CFDataRef bigDec = bigEnc ? _CFDecodeBase64(kCFAllocatorDefault, bigEnc) : NULL;
    CHECK(bigDec != NULL && CFEqual(bigDec, bigData), "long roundtrip failed");
    if (bigDec) CFRelease(bigDec);
    if (bigEnc) CFRelease(bigEnc);
    CFRelease(bigData);

    // Public Basic auth header generation
    CFURLRef url = CFURLCreateWithString(kCFAllocatorDefault, CFSTR("http://example.com/"), NULL);
    CFHTTPMessageRef req = CFHTTPMessageCreateRequest(kCFAllocatorDefault, CFSTR("GET"), url, kCFHTTPVersion1_1);
    Boolean ok = CFHTTPMessageAddAuthentication(req, NULL, CFSTR("user"), CFSTR("pass"), kCFHTTPAuthenticationSchemeBasic, FALSE);
    CHECK(ok, "CFHTTPMessageAddAuthentication Basic failed");
    CFStringRef auth = CFHTTPMessageCopyHeaderFieldValue(req, CFSTR("Authorization"));
    CHECK(auth != NULL && CFEqual(auth, CFSTR("Basic dXNlcjpwYXNz")), "Basic auth header mismatch");
    if (auth) CFRelease(auth);
    CFRelease(req);
    CFRelease(url);

    fprintf(stderr, "%s fails=%d\n", fails ? "FAILED" : "PASSED", fails);
    return fails != 0;
}
