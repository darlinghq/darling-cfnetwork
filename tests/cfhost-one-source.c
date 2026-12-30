// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Lubos Dolezel
//
// An asynchronous host lookup calls its client from the first run loop source that is handled, also for a name that was
// not looked up before. Observed on macOS 26.7.3.

#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <stdio.h>
static int called, failures;
static void done(CFHostRef h, CFHostInfoType t, const CFStreamError *e, void *i) { called++; }
static void run(const char *name, CFHostRef h, CFHostInfoType t)
{
	CFStringRef mode = CFSTR("LookupMode"); CFHostClientContext c = {0}; called = 0;
	CFHostSetClient(h, done, &c); CFHostScheduleWithRunLoop(h, CFRunLoopGetCurrent(), mode);
Boolean started = CFHostStartInfoResolution(h, t, NULL);
	SInt32 r = CFRunLoopRunInMode(mode, 20, true);
	if (!started || r != kCFRunLoopRunHandledSource || called != 1) { printf("FAIL %s: start %d, run %d, called %d\n", name, started, (int)r, called); failures++; }
	CFHostUnscheduleFromRunLoop(h, CFRunLoopGetCurrent(), mode); CFHostSetClient(h, NULL, NULL); CFRelease(h);
}
int main(void)
{
	run("localhost", CFHostCreateWithName(0, CFSTR("localhost")), kCFHostAddresses);
	run("localhost again", CFHostCreateWithName(0, CFSTR("localhost")), kCFHostAddresses);
	run("127.0.0.1", CFHostCreateWithName(0, CFSTR("127.0.0.1")), kCFHostAddresses);
	run("invalid name", CFHostCreateWithName(0, CFSTR("no-such-host.invalid")), kCFHostAddresses);
	if (!failures) printf("PASS\n");
	return failures;
}
