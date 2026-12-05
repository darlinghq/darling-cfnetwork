#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

int main(void)
{
    @autoreleasepool {
        int listener = socket(AF_INET, SOCK_STREAM, 0);
        if (listener < 0) {
            perror("socket");
            return 2;
        }
        struct sockaddr_in address = {
            .sin_len = sizeof(address),
            .sin_family = AF_INET,
            .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
        };
        socklen_t length = sizeof(address);
        if (bind(listener, (struct sockaddr *)&address, length) < 0 ||
            listen(listener, 1) < 0 ||
            getsockname(listener, (struct sockaddr *)&address, &length) < 0) {
            perror("loopback listener");
            close(listener);
            return 2;
        }

        // Accept the TCP handshake and leave the HTTP request unanswered.
        NSString *path = [NSString stringWithFormat:@"http://127.0.0.1:%u/", ntohs(address.sin_port)];
        NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:path]
                                               cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                           timeoutInterval:0.5];
        NSError *error = nil;
        NSData *body = [NSURLConnection sendSynchronousRequest:request returningResponse:NULL error:&error];
        close(listener);

        BOOL passed = body == nil && [[error domain] isEqualToString:NSURLErrorDomain] &&
                      [error code] == NSURLErrorTimedOut;
        printf("%s synchronous timeout: %s\n", passed ? "PASS" : "FAIL",
               error ? [[error description] UTF8String] : "no error returned");
        return passed ? 0 : 1;
    }
}
