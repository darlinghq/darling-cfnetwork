// Copyright (C) 2027 Lubos Dolezel
//
// TXT records of CFNetService: what macOS 26.7.3 makes of a key without '=', of an empty or truncated record,
// of an empty dictionary and of kCFNull as a value.
// usage: cfnetservice-txt-record

#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <CoreServices/CoreServices.h>
#include <stdio.h>
#include <string.h>

static int failures = 0;

#define EXPECT(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); failures++; } } while (0)

static CFDictionaryRef parse(const char *bytes, CFIndex length)
{
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)bytes, length);
    CFDictionaryRef dictionary = CFNetServiceCreateDictionaryWithTXTData(NULL, data);
    CFRelease(data);
    return dictionary;
}

int main(void)
{
    CFDictionaryRef dictionary = parse("\x04" "flag", 5);
    EXPECT(dictionary != NULL && CFDictionaryGetValue(dictionary, CFSTR("flag")) == kCFNull, "a key without '=' has kCFNull");
    if (dictionary != NULL)
        CFRelease(dictionary);

    EXPECT(parse("", 0) == NULL, "a zero-length record gives NULL");

    dictionary = parse("\x01" "a" "\x05" "ab", 5);
    EXPECT(dictionary != NULL && CFDictionaryGetCount(dictionary) == 0, "a truncated record gives an empty dictionary");
    if (dictionary != NULL)
        CFRelease(dictionary);

    CFDictionaryRef empty = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    EXPECT(CFNetServiceCreateTXTDataWithDictionary(NULL, empty) == NULL, "an empty dictionary gives no data");
    CFRelease(empty);

    const void *key = CFSTR("flag");
    const void *value = kCFNull;
    CFDictionaryRef pairs = CFDictionaryCreate(NULL, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDataRef data = CFNetServiceCreateTXTDataWithDictionary(NULL, pairs);
    EXPECT(data != NULL && CFDataGetLength(data) == 5 && memcmp(CFDataGetBytePtr(data), "\x04" "flag", 5) == 0, "kCFNull writes the key alone");
    if (data != NULL)
        CFRelease(data);
    CFRelease(pairs);

    if (failures)
        return 1;
    printf("PASS\n");
    return 0;
}
