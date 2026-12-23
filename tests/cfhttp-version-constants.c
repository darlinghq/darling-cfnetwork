// CFLAGS: -framework CoreFoundation -framework CFNetwork
//
// CFNetwork exports kCFHTTPVersion2_0 and kCFHTTPVersion3_0 with the values
// they have on macOS 26.7.3. Darling's CFNetwork headers do not declare the
// two, so this file does.
#include <CFNetwork/CFNetwork.h>
#include <stdio.h>
#include <string.h>

extern CFStringRef const kCFHTTPVersion2_0;
extern CFStringRef const kCFHTTPVersion3_0;

int main(void)
{
    CFStringRef values[] = {kCFHTTPVersion2_0, kCFHTTPVersion3_0, kCFHTTPVersion1_0, kCFHTTPVersion1_1};
    const char *names[] = {"2_0", "3_0", "1_0", "1_1"};
    const char *expected[] = {"HTTP/2.0", "HTTP/3.0", "HTTP/1.0", "HTTP/1.1"};
    int failures = 0;

    for (int i = 0; i < 4; i++) {
        char text[32] = "";
        if (values[i] == NULL || CFGetTypeID(values[i]) != CFStringGetTypeID() ||
            !CFStringGetCString(values[i], text, sizeof text, kCFStringEncodingUTF8) || text[0] == 0) {
            printf("FAIL kCFHTTPVersion%s is not a non-empty string\n", names[i]);
            return 1;
        }
        printf("kCFHTTPVersion%s = \"%s\"\n", names[i], text);
        if (strcmp(text, expected[i]) != 0) {
            printf("FAIL kCFHTTPVersion%s is not \"%s\"\n", names[i], expected[i]);
            failures++;
        }
    }
    printf("%s\n", failures ? "FAILED" : "ALL PASSED");
    return failures != 0;
}
