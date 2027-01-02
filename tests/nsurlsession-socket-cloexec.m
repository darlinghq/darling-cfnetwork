/* Copyright (C) 2027 Lubos Dolezel */

// The connections that NSURLSession opens are close-on-exec, as on macOS (measured on
// 10.14.4), so a program started by fork and exec does not inherit them. Plain BSD sockets
// stay inherited.

#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

static int listener, port;

// Answers one request per connection and keeps the connection open.
static void* serve(void* unused)
{
	for (;;)
	{
		int c = accept(listener, NULL, NULL);
		if (c < 0)
			return NULL;
		fcntl(c, F_SETFD, FD_CLOEXEC);
		char request[2048];
		struct timeval timeout = { 1, 0 };
		setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
		if (read(c, request, sizeof(request)) > 0)
		{
			const char* reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok";
			write(c, reply, strlen(reply));
		}
	}
}

static int wasOpen[256];

static void snapshot(void)
{
	for (int fd = 0; fd < 256; fd++)
		wasOpen[fd] = fcntl(fd, F_GETFD) >= 0;
}

// Checks the connections to our server opened since the snapshot.
static int check(const char* what, int expectCloseOnExec)
{
	int found = 0, closing = 0;
	for (int fd = 3; fd < 256; fd++)
	{
		struct sockaddr_storage peer;
		socklen_t length = sizeof(peer);
		int flags = fcntl(fd, F_GETFD);
		if (flags < 0 || wasOpen[fd] || getpeername(fd, (struct sockaddr*) &peer, &length))
			continue;
		if (peer.ss_family != AF_INET || ntohs(((struct sockaddr_in*) &peer)->sin_port) != port)
			continue;
		found++;
		closing += (flags & FD_CLOEXEC) != 0;
	}
	int ok = found > 0 && closing == (expectCloseOnExec ? found : 0);
	printf("%s: %d connection(s), %d close-on-exec: %s\n", what, found, closing, ok ? "OK" : "FAIL");
	return !ok;
}

int main(void)
{
	@autoreleasepool
	{
		listener = socket(AF_INET, SOCK_STREAM, 0);
		fcntl(listener, F_SETFD, FD_CLOEXEC);
		struct sockaddr_in address = { .sin_len = sizeof(address), .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
		socklen_t length = sizeof(address);
		if (bind(listener, (struct sockaddr*) &address, length) || listen(listener, 8) || getsockname(listener, (struct sockaddr*) &address, &length))
		{
			perror("server");
			return 1;
		}
		port = ntohs(address.sin_port);
		pthread_t thread;
		pthread_create(&thread, NULL, serve, NULL);

		int failures = 0;
		snapshot();
		int plain = socket(AF_INET, SOCK_STREAM, 0);
		connect(plain, (struct sockaddr*) &address, sizeof(address));
		failures += check("socket()", 0);
		close(plain);

		NSString* url = [NSString stringWithFormat:@"http://127.0.0.1:%d/session", port];
		snapshot();
		__block BOOL done = NO;
		[[[NSURLSession sharedSession] dataTaskWithURL: [NSURL URLWithString: url]
		                             completionHandler: ^(NSData* data, NSURLResponse* response, NSError* error) {
			done = YES;
		}] resume];
		for (int i = 0; i < 100 && !done; i++)
			[NSThread sleepForTimeInterval: 0.1];
		failures += check("NSURLSession", 1);

		return failures != 0;
	}
}
