// Copyright (C) 2026 Lubos Dolezel
//
// Guest test: NSURLConnection, NSURLSession and NSData load data: URLs (RFC 2397). The expected values, those
// that differ from the RFC included, were observed on macOS 10.14.4 and 26.7.3 (x86_64) with the same inputs.
//
// CFLAGS: -framework Foundation -framework CFNetwork -fblocks
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <string.h>

static int failures;

static void expect(const char *url, const char *name, BOOL ok)
{
	if (!ok) {
		printf("FAIL: %s: %s\n", url, name);
		failures++;
	}
}

static BOOL spinUntil(volatile BOOL *done)
{
	NSDate *until = [NSDate dateWithTimeIntervalSinceNow:20];
	while (!*done && [until timeIntervalSinceNow] > 0)
		[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
	return *done;
}

// NSURLConnection and NSURLSession delegate, recording what arrives in which order
@interface Recorder : NSObject <NSURLSessionDataDelegate>
{
@public
	volatile BOOL done;
	NSMutableString *events;
	NSMutableData *data;
	NSURLResponse *response;
	NSError *error;
}
@end

@implementation Recorder
- (id)init
{
	if ((self = [super init])) {
		events = [[NSMutableString alloc] init];
		data = [[NSMutableData alloc] init];
	}
	return self;
}
- (void)got:(NSURLResponse *)r
{
	response = [r retain];
	[events appendString:@"response "];
}
- (void)gotData:(NSData *)d
{
	[data appendData:d];
	[events appendString:@"data "];
}
- (void)ended:(NSError *)e
{
	error = [e retain];
	[events appendString:e ? @"failed" : @"finished"];
	done = YES;
}
- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r { [self got:r]; }
- (void)connection:(NSURLConnection *)c didReceiveData:(NSData *)d { [self gotData:d]; }
- (void)connectionDidFinishLoading:(NSURLConnection *)c { [self ended:nil]; }
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e { [self ended:e]; }
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveResponse:(NSURLResponse *)r
	completionHandler:(void (^)(NSURLSessionResponseDisposition))handler
{
	[self got:r];
	handler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)d { [self gotData:d]; }
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e { [self ended:e]; }
@end

struct expected {
	const char *url;
	const char *mimeType; // NULL: the load fails
	const char *encoding; // NULL: none
	const char *bytes;
	int length;
};

#define OK(url, type, encoding, bytes) { url, type, encoding, bytes, sizeof(bytes) - 1 }
#define BAD(url) { url, NULL, NULL, NULL, 0 }

static const struct expected cases[] = {
	OK("data:,Hello%20World", "text/plain", NULL, "Hello World"),
	OK("data:,", "text/plain", NULL, ""),
	OK("data:;base64,", "text/plain", NULL, ""),
	OK("data:text/html,%3Cb%3Ex%3C%2Fb%3E", "text/html", NULL, "<b>x</b>"),
	OK("data:text/plain;charset=utf-8,%C3%A9", "text/plain", "utf-8", "\xc3\xa9"),
	OK("data:;charset=utf-8,x", "text/plain", "utf-8", "x"),
	OK("data:TEXT/PLAIN;CHARSET=UTF-8,x", "text/plain", "utf-8", "x"),
	OK("data:text/plain;charset=utf-8;charset=latin1,x", "text/plain", "utf-8", "x"),
	OK("data:text/plain;%20charset=%20utf-8%20,x", "text/plain", "utf-8", "x"),
	OK("data:text/plain;charset=%22utf-8%22,x", "text/plain", "\"utf-8\"", "x"),
	OK("data:text/html;charset=,x", "text/html", NULL, "x"),
	OK("data:;charset,x", "text/plain", NULL, "x"),
	OK("data:;base64,SGVsbG8=", "text/plain", NULL, "Hello"),
	OK("data:;base64,SGVs%20bG8=", "text/plain", NULL, "Hello"),
	OK("data:;base64,SGVs%0AbG8=", "text/plain", NULL, "Hello"),
	OK("data:;base64,SGV=bG8=", "text/plain", NULL, "Helo"),
	OK("data:;base64,YQ==YQ==", "text/plain", NULL, "aa"),
	OK("data:;base64,YQ%3D%3D", "text/plain", NULL, "a"),
	OK("data:;base64,YR==", "text/plain", NULL, "a"),
	OK("data:;BASE64,YQ==", "text/plain", NULL, "a"),
	OK("data:;base64foo,YQ==", "text/plain", NULL, "a"),
	OK("data:;xbase64,YQ==", "text/plain", NULL, "YQ=="),
	OK("data:text/plain;%20base64%20,YQ==", "text/plain", NULL, "YQ=="),
	OK("data:base64,YQ==", "text/plain", NULL, "YQ=="),
	OK("data:text/plain%3Bbase64,YQ==", "text/plain", NULL, "a"),
	OK("data:text/plain;base64;charset=utf-8,YQ==", "text/plain", "utf-8", "a"),
	OK("DATA:TEXT/HTML;BASE64,PGI+", "text/html", NULL, "<b>"),
	OK("data:image/png;base64,iVBORw0KGgo=", "image/png", NULL, "\x89PNG\r\n\x1a\n"),
	OK("data:application/octet-stream,%00%FF", "application/octet-stream", NULL, "\x00\xff"),
	OK("data:,a,b;base64", "text/plain", NULL, "a,b;base64"),
	OK("data:,a?b=c", "text/plain", NULL, "a?b=c"),
	OK("data:,x%23y%3F", "text/plain", NULL, "x#y?"),
	OK("data:text,abc", "text/plain", NULL, "abc"),
	OK("data:%20text/plain%20,x", "text/plain", NULL, "x"),
	OK("data:%74ext/html,x", "text/html", NULL, "x"),
	OK("data:a/,x", "a/", NULL, "x"),
	OK("data:%FF/a,x", "%ff/a", NULL, "x"),
	BAD("data:"),
	BAD("data:text/plain"),
	BAD("data:/,x"),
	BAD("data:/text/plain,x"),
	BAD("data://text/plain,abc"),
	BAD("data:text/plain;base64%2CYQ=="),
	BAD("data:;base64,SGVsbG8"),
	BAD("data:;base64,SGVsbG8=="),
	BAD("data:;base64,!!!!"),
	BAD("data:;base64,SGVs-_8="),
	BAD("data:;base64,S"),
	BAD("data:;base64,Y==="),
	BAD("data:;base64,YQ==x"),
	BAD("data:;base64,YQ==%00"),
};

static void compare(const struct expected *e, const char *api, NSData *data, NSURLResponse *response, NSError *error)
{
	char what[64];
#define EXPECT(name, c) do { snprintf(what, sizeof(what), "%s: %s", api, name); expect(e->url, what, c); } while (0)
	if (e->mimeType == NULL) {
		EXPECT("error", [[error domain] isEqualToString:(NSString *)kCFErrorDomainCFNetwork] && [error code] == -10);
		EXPECT("no response", response == nil);
		EXPECT("no data", [data length] == 0);
		return;
	}
	EXPECT("no error", error == nil);
	EXPECT("class", response != nil && ![response isKindOfClass:[NSHTTPURLResponse class]]);
	EXPECT("MIME type", [[response MIMEType] isEqualToString:[NSString stringWithUTF8String:e->mimeType]]);
	EXPECT("encoding name", e->encoding
		? [[response textEncodingName] isEqualToString:[NSString stringWithUTF8String:e->encoding]]
		: [response textEncodingName] == nil);
	EXPECT("length", [response expectedContentLength] == e->length);
	EXPECT("data", data != nil && [data isEqualToData:[NSData dataWithBytes:e->bytes length:e->length]]);
#undef EXPECT
}

static void loadAll(const struct expected *e)
{
	NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:e->url]];
	expect(e->url, "NSURL", url != nil);
	if (url == nil)
		return;
	NSURLRequest *request = [NSURLRequest requestWithURL:url];
	const char *order = e->mimeType == NULL ? "failed" : e->length ? "response data finished" : "response finished";

	NSURLResponse *response = nil;
	NSError *error = nil;
	NSData *data = [NSURLConnection sendSynchronousRequest:request returningResponse:&response error:&error];
	compare(e, "synchronous NSURLConnection", data, response, error);

	Recorder *connection = [[[Recorder alloc] init] autorelease];
	[NSURLConnection connectionWithRequest:request delegate:connection];
	expect(e->url, "NSURLConnection ends", spinUntil(&connection->done));
	expect(e->url, "NSURLConnection: order", [connection->events isEqualToString:[NSString stringWithUTF8String:order]]);
	compare(e, "NSURLConnection", connection->data, connection->response, connection->error);

	__block volatile BOOL done = NO;
	__block NSData *body = nil;
	__block NSURLResponse *handlerResponse = nil;
	__block NSError *handlerError = nil;
	[[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *d, NSURLResponse *r, NSError *failure) {
		body = [d retain];
		handlerResponse = [r retain];
		handlerError = [failure retain];
		done = YES;
	}] resume];
	expect(e->url, "the completion handler is called", spinUntil(&done));
	compare(e, "NSURLSession completion handler", body, handlerResponse, handlerError);

	Recorder *task = [[[Recorder alloc] init] autorelease];
	NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
		delegate:task delegateQueue:[NSOperationQueue mainQueue]];
	[[session dataTaskWithURL:url] resume];
	expect(e->url, "the task completes", spinUntil(&task->done));
	expect(e->url, "NSURLSession delegate: order", [task->events isEqualToString:[NSString stringWithUTF8String:order]]);
	compare(e, "NSURLSession delegate", task->data, task->response, task->error);
	[session finishTasksAndInvalidate];
}

int main(void)
{
	@autoreleasepool {
		for (size_t idx = 0; idx < sizeof(cases) / sizeof(cases[0]); idx++) {
			@autoreleasepool {
				loadAll(&cases[idx]);
			}
		}

		// more connections than the loader runs at once, and data larger than a stream buffer
		NSMutableString *big = [NSMutableString stringWithString:@"data:,"];
		for (int i = 0; i < 10000; i++)
			[big appendString:@"0123456789"];
		for (int i = 0; i < 40; i++) {
			@autoreleasepool {
				NSData *d = [NSData dataWithContentsOfURL:[NSURL URLWithString:big]];
				expect("data:, with 100000 bytes", "NSData", [d length] == 100000);
			}
		}

		// the request method does not matter
		NSMutableURLRequest *post = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"data:,x"]];
		[post setHTTPMethod:@"HEAD"];
		NSData *d = [NSURLConnection sendSynchronousRequest:post returningResponse:NULL error:NULL];
		expect("data:,x", "HEAD", [d length] == 1);
		expect("data:;charset=utf-8,%C3%A9", "NSString", [[NSString stringWithContentsOfURL:
			[NSURL URLWithString:@"data:;charset=utf-8,%C3%A9"] usedEncoding:NULL error:NULL] isEqualToString:
			[NSString stringWithUTF8String:"\xc3\xa9"]]);

		printf(failures ? "FAILED %d\n" : "ALL PASSED\n", failures);
	}
	return failures != 0;
}
