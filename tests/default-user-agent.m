// CFLAGS: -framework Foundation -framework CFNetwork -framework CoreServices
// Copyright (C) 2026 Darling Developers
// The default User-Agent: the function that Podcasts imports, what each loader sends, and the names of app bundles.
// The test also passes on macOS 26.7.3.
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

CFStringRef _CFNetworkCopyDefaultUserAgentString(CFAllocatorRef allocator);

static int failures;
static char received[8192];

static void *answerOne(void *argument) {
    struct pollfd server = { .fd = (int) (long) argument, .events = POLLIN };
    if (poll(&server, 1, 10000) != 1)
        return NULL;
    int client = accept(server.fd, NULL, NULL);
    ssize_t length = 0, got;
    while (length < (ssize_t) sizeof(received) - 1 && (got = read(client, received + length, sizeof(received) - 1 - length)) > 0) {
        length += got;
        received[length] = 0;
        if (strstr(received, "\r\n\r\n"))
            break;
    }
    const char answer[] = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
    write(client, answer, sizeof(answer) - 1);
    close(client);
    return NULL;
}

// What the server receives as User-Agent while the block loads the URL.
static void checkLoader(const char *name, NSString *expected, void (^load)(NSURL *)) {
    int server = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t size = sizeof(address);
    pthread_t thread;
    memset(received, 0, sizeof(received));
    bind(server, (struct sockaddr *) &address, sizeof(address));
    listen(server, 1);
    getsockname(server, (struct sockaddr *) &address, &size);
    pthread_create(&thread, NULL, answerOne, (void *) (long) server);
    load([NSURL URLWithString: [NSString stringWithFormat: @"http://127.0.0.1:%d/", ntohs(address.sin_port)]]);
    pthread_join(thread, NULL);
    close(server);
    NSString *line = [NSString stringWithFormat: @"\r\nUser-Agent: %@\r\n", expected];
    if (!strstr(received, [line UTF8String])) {
        printf("FAIL %s sent:\n%s", name, received);
        failures++;
    }
}

// Runs a copy of this program in an app bundle.
static void checkBundle(NSString *program, NSDictionary *info, NSString *expected) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *app = [NSTemporaryDirectory() stringByAppendingPathComponent: [NSString stringWithFormat: @"agent-%d.app", getpid()]];
    NSString *folder = [app stringByAppendingPathComponent: @"Contents/MacOS"];
    NSMutableDictionary *all = [NSMutableDictionary dictionaryWithDictionary: info];
    [all setObject: @"Ex e" forKey: @"CFBundleExecutable"];
    [all setObject: @"org.darlinghq.agent" forKey: @"CFBundleIdentifier"];
    [files createDirectoryAtPath: folder withIntermediateDirectories: YES attributes: nil error: NULL];
    [all writeToFile: [app stringByAppendingPathComponent: @"Contents/Info.plist"] atomically: YES];
    [files copyItemAtPath: program toPath: [folder stringByAppendingPathComponent: @"Ex e"] error: NULL];

    NSTask *task = [[[NSTask alloc] init] autorelease];
    NSPipe *output = [NSPipe pipe];
    [task setLaunchPath: [folder stringByAppendingPathComponent: @"Ex e"]];
    [task setArguments: [NSArray arrayWithObject: @"print"]];
    [task setStandardOutput: output];
    [task launch];
    NSData *data = [[output fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    [files removeItemAtPath: app error: NULL];
    NSString *agent = [[[NSString alloc] initWithData: data encoding: NSUTF8StringEncoding] autorelease];
    if (![agent hasPrefix: [expected stringByAppendingString: @" CFNetwork/"]]) {
        printf("FAIL %s: %s\n", [expected UTF8String], [agent UTF8String]);
        failures++;
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *agent = [(NSString *) _CFNetworkCopyDefaultUserAgentString(NULL) autorelease];
        if (argc > 1) {
            printf("%s", [agent UTF8String]);
            return 0;
        }
        char path[4096];
        uint32_t size = sizeof(path);
        _NSGetExecutablePath(path, &size);
        NSString *program = [NSString stringWithUTF8String: path];
        NSPredicate *form = [NSPredicate predicateWithFormat: @"SELF MATCHES %@",
            @"[^ /]+ \\(unknown version\\) CFNetwork/[0-9]+\\.[0-9]+\\.[0-9]+ Darwin/[0-9.]+"];
        if (![form evaluateWithObject: agent]) {
            printf("FAIL form: %s\n", [agent UTF8String]);
            failures++;
        }

        checkLoader("NSURLSession", agent, ^(NSURL *url) {
            [[[NSURLSession sharedSession] dataTaskWithURL: url] resume];
        });
        checkLoader("NSURLConnection", agent, ^(NSURL *url) {
            [NSURLConnection sendSynchronousRequest: [NSURLRequest requestWithURL: url] returningResponse: NULL error: NULL];
        });
        checkLoader("CFHTTPStream", agent, ^(NSURL *url) {
            CFHTTPMessageRef request = CFHTTPMessageCreateRequest(NULL, CFSTR("GET"), (CFURLRef) url, kCFHTTPVersion1_1);
            CFReadStreamRef stream = CFReadStreamCreateForHTTPRequest(NULL, request);
            UInt8 body[8];
            CFReadStreamOpen(stream);
            CFReadStreamRead(stream, body, sizeof(body));
            CFReadStreamClose(stream);
            CFRelease(stream);
            CFRelease(request);
        });

        checkBundle(program, @{}, @"Ex%20e (unknown version)");
        checkBundle(program, @{ @"CFBundleName": @"Name", @"CFBundleVersion": @"12", @"CFBundleShortVersionString": @"9.9" }, @"Name/12");
        checkBundle(program, @{ @"CFBundleName": @"Name", @"CFBundleShortVersionString": @"9.9" }, @"Name (unknown version)");
        checkBundle(program, @{ @"CFBundleName": @"A+b/c(d)!&:;=?@#$%41*,\"[]{}|\\^`~_.-<>'z", @"CFBundleVersion": @"1 2/\u00e4" },
            @"A+b%2Fc%28d%29!&%3A%3B%3D%3F%40%23$%2541*%2C%22%5B%5D%7B%7D%7C%5C%5E%60~_.-%3C%3E'z/1%202%2F%C3%A4");
        puts(failures ? "FAILED" : "PASS");
    }
    return failures != 0;
}
