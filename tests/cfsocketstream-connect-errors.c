/* Copyright (C) 2026 Darling Developers */
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>

/*
 * A socket stream opens only once its connect has finished. A
 * refused connect fails the open with ECONNREFUSED, and a host whose first
 * address refuses falls back to the next one.
 * usage: cfsocketstream-connect-errors PORT
 * PORT has a listener on 127.0.0.1 only, e.g. python3 -m http.server --bind 127.0.0.1 PORT;
 * "localhost" must resolve to ::1 before 127.0.0.1.
 * Prints PASS/FAIL lines; the exit status is the number of failures.
 */

static int failures;
#define CHECK(cond, what) do { \
	if (cond) printf("PASS: %s\n", what); else { printf("FAIL: %s\n", what); failures++; } \
} while (0)

static CFStreamStatus openStatus(CFStringRef host, UInt32 port, CFStreamError *error)
{
	CFWriteStreamRef stream = NULL;
	CFStreamCreatePairWithSocketToHost(NULL, host, port, NULL, &stream);
	CFWriteStreamScheduleWithRunLoop(stream, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
	CFWriteStreamOpen(stream);

	CFStreamStatus status = CFWriteStreamGetStatus(stream);
	for (int i = 0; i < 100 && (status == kCFStreamStatusOpening || status == kCFStreamStatusNotOpen); i++) {
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
		status = CFWriteStreamGetStatus(stream);
	}
	*error = CFWriteStreamGetError(stream);
	CFWriteStreamClose(stream);
	CFRelease(stream);
	return status;
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		fprintf(stderr, "usage: %s PORT\n", argv[0]);
		return 2;
	}
	setvbuf(stdout, NULL, _IOLBF, 0);
	UInt32 port = (UInt32)atoi(argv[1]);
	CFStreamError error;

	// Opening early was a race with CFSocket's manager thread; repeat to hit it.
	int refused = 0, fellBack = 0;
	for (int i = 0; i < 20; i++) {
		if (openStatus(CFSTR("127.0.0.1"), 1, &error) == kCFStreamStatusError &&
		    error.domain == kCFStreamErrorDomainPOSIX && error.error == ECONNREFUSED)
			refused++;
		if (openStatus(CFSTR("localhost"), port, &error) == kCFStreamStatusOpen)
			fellBack++;
	}
	printf("refused %d/20, fell back %d/20\n", refused, fellBack);
	CHECK(refused == 20, "a refused connect fails the open with ECONNREFUSED");
	CHECK(fellBack == 20, "localhost falls back from ::1 to 127.0.0.1");

	printf("%s\n", failures ? "FAILED" : "ALL PASSED");
	return failures;
}
