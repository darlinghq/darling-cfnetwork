// Copyright (C) 2026 Lubos Dolezel
//
// CFStreamCreateBoundPair: a read stream and a write stream joined to each other. Both are returned unopened,
// what is written to the write stream is read from the read stream, closing the write stream ends the
// read stream, and each output pointer may be NULL. Also builds and runs on macOS.
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <string.h>

static int failures;

static void expect(int ok, const char *what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok)
        failures++;
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    CFReadStreamRef in = NULL;
    CFWriteStreamRef out = NULL;
    CFStreamCreateBoundPair(kCFAllocatorDefault, &in, &out, 4096);
    expect(in != NULL && out != NULL, "both streams are created");
    if (in == NULL || out == NULL)
        return 1;
    expect(CFReadStreamGetStatus(in) == kCFStreamStatusNotOpen && CFWriteStreamGetStatus(out) == kCFStreamStatusNotOpen, "the streams are returned unopened");
    expect(CFReadStreamOpen(in) && CFWriteStreamOpen(out), "the streams open");

    CFIndex w = CFWriteStreamWrite(out, (const UInt8 *)"ping", 4);
    UInt8 buf[16] = { 0 };
    CFIndex r = CFReadStreamRead(in, buf, sizeof(buf));
    expect(w == 4 && r == 4 && memcmp(buf, "ping", 4) == 0, "written bytes are read back");

    w = CFWriteStreamWrite(out, (const UInt8 *)"ab", 2);
    w += CFWriteStreamWrite(out, (const UInt8 *)"cd", 2);
    memset(buf, 0, sizeof(buf));
    r = 0;
    for (int i = 0; i < 10 && r < 4; i++) {
        CFIndex n = CFReadStreamRead(in, buf + r, (CFIndex)sizeof(buf) - r);
        if (n <= 0)
            break;
        r += n;
    }
    expect(w == 4 && r == 4 && memcmp(buf, "abcd", 4) == 0, "several writes arrive in order");

    CFWriteStreamClose(out);
    CFIndex eof = CFReadStreamRead(in, buf, sizeof(buf));
    expect(eof == 0 && CFReadStreamGetStatus(in) == kCFStreamStatusAtEnd, "closing the write stream ends the read stream");
    CFReadStreamClose(in);
    CFRelease(in);
    CFRelease(out);

    CFReadStreamRef onlyIn = (CFReadStreamRef)1;
    CFStreamCreateBoundPair(kCFAllocatorDefault, &onlyIn, NULL, 1024);
    expect(onlyIn != NULL && onlyIn != (CFReadStreamRef)1, "the write stream pointer may be NULL");
    if (onlyIn != NULL && onlyIn != (CFReadStreamRef)1)
        CFRelease(onlyIn);
    CFWriteStreamRef onlyOut = (CFWriteStreamRef)1;
    CFStreamCreateBoundPair(kCFAllocatorDefault, NULL, &onlyOut, 1024);
    expect(onlyOut != NULL && onlyOut != (CFWriteStreamRef)1, "the read stream pointer may be NULL");
    if (onlyOut != NULL && onlyOut != (CFWriteStreamRef)1)
        CFRelease(onlyOut);

    printf("%s\n", failures ? "FAIL" : "PASS");
    return failures != 0;
}
