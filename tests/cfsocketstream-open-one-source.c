// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Lubos Dolezel
//
// A program may open a socket stream in a mode of its own and run that mode until one source was handled. That source
// is the one that reports the open or the error, not the host lookup or an address that did not answer before.
// Observed on macOS 26.7.3 for all cases below. Loopback only.

#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static CFStreamEventType got; static int failures;
static void event(CFReadStreamRef s, CFStreamEventType t, void *i) { got |= t; }
// One handled source, and the client has been told.
static void run(const char *name, CFReadStreamRef r, CFStreamEventType expected)
{
	CFStringRef mode = CFSTR("OpenMode"); CFStreamClientContext c = {0};
	got = 0;
	CFReadStreamSetClient(r, kCFStreamEventOpenCompleted | kCFStreamEventErrorOccurred, event, &c);
	CFReadStreamScheduleWithRunLoop(r, CFRunLoopGetCurrent(), mode);
	Boolean opened = CFReadStreamOpen(r);
	SInt32 result = CFRunLoopRunInMode(mode, 10, true);
	if (!opened || result != kCFRunLoopRunHandledSource || got != expected) {
		printf("FAIL %s: open %d, run %d, events %d\n", name, opened, (int)result, (int)got);
		failures++;
	}
	CFReadStreamUnscheduleFromRunLoop(r, CFRunLoopGetCurrent(), mode);
	CFReadStreamSetClient(r, 0, NULL, NULL); CFReadStreamClose(r); CFRelease(r);
}
int main(void)
{
	setvbuf(stdout, 0, _IONBF, 0);
	struct sockaddr_in a = { .sin_len = sizeof a, .sin_family = AF_INET, .sin_addr = { htonl(INADDR_LOOPBACK) } }; socklen_t l = sizeof a;
	int s = socket(AF_INET, SOCK_STREAM, 0); bind(s, (struct sockaddr *)&a, l); listen(s, 16); getsockname(s, (struct sockaddr *)&a, &l);
	int port = ntohs(a.sin_port); CFReadStreamRef r; CFWriteStreamRef w;
	CFDataRef ad = CFDataCreate(0, (UInt8 *)&a, sizeof a);
	CFHostRef h = CFHostCreateWithAddress(0, ad);
	CFStreamCreatePairWithSocketToCFHost(0, h, port, &r, &w); run("host with an address", r, kCFStreamEventOpenCompleted); CFRelease(w);
	h = CFHostCreateWithName(0, CFSTR("127.0.0.1")); CFStreamCreatePairWithSocketToCFHost(0, h, port, &r, &w); run("host named 127.0.0.1", r, kCFStreamEventOpenCompleted); CFRelease(w);
	h = CFHostCreateWithName(0, CFSTR("localhost")); CFHostStartInfoResolution(h, kCFHostAddresses, NULL);
	CFStreamCreatePairWithSocketToCFHost(0, h, port, &r, &w); run("resolved host", r, kCFStreamEventOpenCompleted); CFRelease(w);
	h = CFHostCreateWithName(0, CFSTR("localhost")); CFStreamCreatePairWithSocketToCFHost(0, h, port, &r, &w); run("unresolved host", r, kCFStreamEventOpenCompleted); CFRelease(w);
	CFStreamCreatePairWithSocketToHost(0, CFSTR("127.0.0.1"), port, &r, &w); run("address string", r, kCFStreamEventOpenCompleted); CFRelease(w);
	CFStreamCreatePairWithSocketToHost(0, CFSTR("localhost"), port, &r, &w); run("name string", r, kCFStreamEventOpenCompleted); CFRelease(w);
	CFSocketSignature sig = { PF_INET, SOCK_STREAM, IPPROTO_TCP, ad }; CFStreamCreatePairWithPeerSocketSignature(0, &sig, &r, &w); run("socket signature", r, kCFStreamEventOpenCompleted); CFRelease(w);
	CFStreamCreatePairWithSocketToHost(0, CFSTR("127.0.0.1"), 1, &r, &w); run("refused", r, kCFStreamEventErrorOccurred); CFRelease(w);
	if (!failures) printf("PASS\n");
	return failures;
}
