// CFLAGS: -framework CoreFoundation -framework CFNetwork
//
// CFNetwork exports kCFHTTPVersion2_0 and kCFHTTPVersion3_0: strings that
// differ from each other and from the HTTP/1 constants. The values are printed
// but not checked, because they are unverified on macOS. Darling's CFNetwork
// headers do not declare the two, so this file does.
#include <CFNetwork/CFNetwork.h>
#include <stdio.h>

extern CFStringRef const kCFHTTPVersion2_0;
extern CFStringRef const kCFHTTPVersion3_0;

int main(void)
{
    CFStringRef values[] = {kCFHTTPVersion2_0, kCFHTTPVersion3_0, kCFHTTPVersion1_0, kCFHTTPVersion1_1};
    const char *names[] = {"2_0", "3_0", "1_0", "1_1"};
    int failures = 0;

    for (int i = 0; i < 4; i++) {
        char text[32] = "";
        if (values[i] == NULL || CFGetTypeID(values[i]) != CFStringGetTypeID() ||
            !CFStringGetCString(values[i], text, sizeof text, kCFStringEncodingUTF8) || text[0] == 0) {
            printf("FAIL kCFHTTPVersion%s is not a non-empty string\n", names[i]);
            return 1;
        }
        printf("kCFHTTPVersion%s = \"%s\"\n", names[i], text);
    }
    // the two new ones against all the others
    for (int i = 0; i < 2; i++) {
        for (int j = i + 1; j < 4; j++) {
            if (CFEqual(values[i], values[j])) {
                printf("FAIL kCFHTTPVersion%s equals kCFHTTPVersion%s\n", names[i], names[j]);
                failures++;
            }
        }
    }
    printf("%s\n", failures ? "FAILED" : "ALL PASSED");
    return failures != 0;
}
