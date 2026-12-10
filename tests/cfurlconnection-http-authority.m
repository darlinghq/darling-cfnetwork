/* Copyright (C) 2026 Lubos Dolezel */

/* Pass the port of cfurlconnection-test-server.py on localhost. */
#import <Foundation/Foundation.h>
#include <stdio.h>

int main(int argc, char **argv)
{
    if (argc != 2)
        return 2;

    @autoreleasepool {
        NSArray *prefixes = @[@"http://", @"http:/", @"http:", @"HTTP:/"];
        NSData *expected = [@"plain body" dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *prefix in prefixes) {
            NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
                @"%@127.0.0.1:%s/plain?q=%%2F", prefix, argv[1]]];
            NSURLRequest *request = [NSURLRequest requestWithURL:url
                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:5.0];
            NSURLResponse *response = nil;
            NSError *error = nil;
            NSData *body = [NSURLConnection sendSynchronousRequest:request
                returningResponse:&response error:&error];

            if (!body || ![body isEqualToData:expected] ||
                [(NSHTTPURLResponse *)response statusCode] != 200 ||
                ![request.URL.absoluteString isEqualToString:url.absoluteString]) {
                fprintf(stderr, "%s: %s (%ld)\n", prefix.UTF8String,
                    error.domain.UTF8String ?: "unexpected response", (long)error.code);
                return 1;
            }
        }
    }

    puts("PASS: CFNetwork accepts zero or one authority slash during HTTP loading");
    return 0;
}
