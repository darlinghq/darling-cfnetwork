// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: NSURLSession loads file: URLs. A file answers a plain NSURLResponse (not an HTTP one)
// with the file's length and the MIME type of its extension, to the completion handler or to the delegate
// (response, data, completion, in that order); cancelling at the response gives NSURLErrorCancelled and no data.
// A missing file gives NSURLErrorFileDoesNotExist, a directory NSURLErrorFileIsDirectory.
// The expected values were observed on macOS 26.7.3 and 10.14.4 (x86_64) with the same inputs.
//
// CFLAGS: -framework Foundation -fblocks
#import <Foundation/Foundation.h>
#include <stdio.h>

static int failures;

static void report(const char *name, BOOL ok)
{
	printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
	if (!ok)
		failures++;
}

static BOOL spinUntil(BOOL *done)
{
	NSDate *until = [NSDate dateWithTimeIntervalSinceNow:20];
	while (!*done && [until timeIntervalSinceNow] > 0)
		[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
	return *done;
}

@interface Delegate : NSObject <NSURLSessionDataDelegate>
{
@public
	BOOL done, cancel;
	NSMutableString *events;
	NSMutableData *data;
	NSError *error;
}
@end

@implementation Delegate
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response
	completionHandler:(void (^)(NSURLSessionResponseDisposition))handler
{
	[events appendString:@"response "];
	handler(cancel ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)chunk
{
	[events appendString:@"data "];
	[data appendData:chunk];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)e
{
	[events appendString:@"complete"];
	error = [e retain];
	done = YES;
}
@end

static void withHandler(NSURL *url, NSData **data, NSURLResponse **response, NSError **error)
{
	__block BOOL done = NO;
	__block NSData *d = nil;
	__block NSURLResponse *r = nil;
	__block NSError *e = nil;
	[[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *a, NSURLResponse *b, NSError *c) {
		d = [a retain];
		r = [b retain];
		e = [c retain];
		done = YES;
	}] resume];
	report("the completion handler is called", spinUntil((BOOL *)&done));
	*data = d;
	*response = r;
	*error = e;
}

int main(void)
{
	@autoreleasepool {
		NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"nsurlsession-file.html"];
		NSData *contents = [@"<html>x</html>" dataUsingEncoding:NSUTF8StringEncoding];
		[contents writeToFile:path atomically:YES];
		NSURL *file = [NSURL fileURLWithPath:path];

		NSData *data;
		NSURLResponse *response;
		NSError *error;
		withHandler(file, &data, &response, &error);
		report("a file: its contents", [data isEqualToData:contents] && error == nil);
		report("a file: a plain NSURLResponse", response != nil && ![response isKindOfClass:[NSHTTPURLResponse class]]);
		report("a file: MIME type and length", [[response MIMEType] isEqualToString:@"text/html"]
			&& [response expectedContentLength] == (long long)[contents length]);

		withHandler([NSURL fileURLWithPath:@"/nonexistent-nsurlsession-file"], &data, &response, &error);
		report("a missing file", data == nil && [[error domain] isEqualToString:NSURLErrorDomain]
			&& [error code] == NSURLErrorFileDoesNotExist);
		withHandler([NSURL fileURLWithPath:NSTemporaryDirectory()], &data, &response, &error);
		report("a directory", data == nil && [error code] == NSURLErrorFileIsDirectory);

		// a request with a timeout of 0 loads too, through either interface
		NSMutableURLRequest *untimed = [NSMutableURLRequest requestWithURL:file];
		[untimed setTimeoutInterval:0];
		NSURLResponse *syncResponse = nil;
		data = [NSURLConnection sendSynchronousRequest:untimed returningResponse:&syncResponse error:&error];
		report("timeout 0: synchronous NSURLConnection", [data isEqualToData:contents] && syncResponse != nil);
		__block BOOL done = NO;
		__block NSData *sessionData = nil;
		[[[NSURLSession sharedSession] dataTaskWithRequest:untimed completionHandler:^(NSData *a, NSURLResponse *b, NSError *c) {
			sessionData = [a retain];
			done = YES;
		}] resume];
		report("timeout 0: NSURLSession", spinUntil((BOOL *)&done) && [sessionData isEqualToData:contents]);

		for (int cancel = 0; cancel < 2; cancel++) {
			Delegate *delegate = [[Delegate alloc] init];
			delegate->cancel = cancel;
			delegate->events = [[NSMutableString alloc] init];
			delegate->data = [[NSMutableData alloc] init];
			NSURLSession *session = [NSURLSession
				sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
				delegate:delegate delegateQueue:[NSOperationQueue mainQueue]];
			NSURLSessionDataTask *task = [session dataTaskWithURL:file];
			[task resume];
			report("the task completes", spinUntil(&delegate->done));
			if (cancel) {
				report("cancel at the response: order", [delegate->events isEqualToString:@"response complete"]);
				report("cancel at the response: error", [delegate->error code] == NSURLErrorCancelled);
			} else {
				report("delegate: order", [delegate->events isEqualToString:@"response data complete"]);
				report("delegate: contents", [delegate->data isEqualToData:contents] && delegate->error == nil);
				report("delegate: the task has the response", [[[task response] MIMEType] isEqualToString:@"text/html"]);
			}
			[session finishTasksAndInvalidate];
		}
		[[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
		printf(failures ? "FAILED %d\n" : "ALL PASSED\n", failures);
	}
	return failures != 0;
}
