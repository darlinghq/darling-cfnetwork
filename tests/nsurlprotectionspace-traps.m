// Guest test: reading serverTrust, distinguishedNames, and receivesCredentialSecurely on
// NSURLProtectionSpace, secure-coding NSURLAuthenticationChallenge, and calling CFURLAuthChallenge
// getters do not trap.
// CFLAGS: -fno-objc-arc -framework Foundation -framework CFNetwork
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Security/Security.h>
#include <stdio.h>

typedef const struct _CFURLProtectionSpace *CFURLProtectionSpaceRef;
typedef const struct __CFURLAuthChallenge *CFURLAuthChallengeRef;
typedef const void *CFURLCredentialRef;
typedef const void *CFURLResponseRef;

extern CFArrayRef CFURLProtectionSpaceGetDistinguishedNames(CFURLProtectionSpaceRef space);
extern SecTrustRef CFURLProtectionSpaceGetServerTrust(CFURLProtectionSpaceRef space);
extern Boolean CFURLProtectionSpaceReceivesCredentialSecurely(CFURLProtectionSpaceRef space);

extern CFURLAuthChallengeRef CFURLAuthChallengeCreateWithCFHTTPAuthentication(CFAllocatorRef allocator, const void *auth);
extern CFURLProtectionSpaceRef CFURLAuthChallengeGetProtectionSpace(CFURLAuthChallengeRef challenge);
extern CFURLCredentialRef CFURLAuthChallengeGetCredential(CFURLAuthChallengeRef challenge);
extern CFURLResponseRef CFURLAuthChallengeGetResponse(CFURLAuthChallengeRef challenge);
extern CFIndex CFURLAuthChallengeGetPreviousFailureCount(CFURLAuthChallengeRef challenge);
extern CFErrorRef CFURLAuthChallengeGetError(CFURLAuthChallengeRef challenge);

@interface NSURLAuthenticationChallenge (TestSecureCoding) <NSSecureCoding>
@end

@interface NonKeyedTestCoder : NSCoder
@end

@implementation NonKeyedTestCoder
- (BOOL)allowsKeyedCoding { return NO; }
@end

static int failures = 0;

static void check(const char *name, int cond)
{
    if (cond)
    {
        printf("PASS: %s\n", name);
    }
    else
    {
        printf("FAIL: %s\n", name);
        failures++;
    }
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool
    {
        NSArray *protocols = @[
            NSURLProtectionSpaceHTTP,
            NSURLProtectionSpaceHTTPS,
            NSURLProtectionSpaceFTP,
        ];
        NSArray *methods = @[
            NSURLAuthenticationMethodDefault,
            NSURLAuthenticationMethodHTTPBasic,
            NSURLAuthenticationMethodHTTPDigest,
            NSURLAuthenticationMethodHTMLForm,
            NSURLAuthenticationMethodNTLM,
            NSURLAuthenticationMethodNegotiate,
            NSURLAuthenticationMethodServerTrust,
            NSURLAuthenticationMethodClientCertificate,
        ];

        int allNonTrap = 1;
        for (NSString *proto in protocols)
        {
            for (NSString *method in methods)
            {
                NSURLProtectionSpace *space = [[[NSURLProtectionSpace alloc]
                    initWithHost:@"example.test"
                            port:443
                        protocol:proto
                           realm:@"realm"
            authenticationMethod:method] autorelease];
                SecTrustRef trust = [space serverTrust];
                NSArray *dns = [space distinguishedNames];
                BOOL secure = [space receivesCredentialSecurely];
                BOOL isProxy = [space isProxy];
                if (trust != NULL || dns != nil || isProxy)
                {
                    allNonTrap = 0;
                }
                BOOL expectSecure = [proto isEqualToString:NSURLProtectionSpaceHTTPS]
                    || [method isEqualToString:NSURLAuthenticationMethodHTTPDigest]
                    || [method isEqualToString:NSURLAuthenticationMethodNTLM]
                    || [method isEqualToString:NSURLAuthenticationMethodNegotiate]
                    || [method isEqualToString:NSURLAuthenticationMethodServerTrust]
                    || [method isEqualToString:NSURLAuthenticationMethodClientCertificate];
                if (secure != expectSecure)
                {
                    allNonTrap = 0;
                }
            }
        }
        check("server protection spaces return expected serverTrust/distinguishedNames/receivesCredentialSecurely", allNonTrap);

        check("CFURLProtectionSpace NULL getters do not crash",
              CFURLProtectionSpaceGetDistinguishedNames(NULL) == NULL
              && CFURLProtectionSpaceGetServerTrust(NULL) == NULL
              && !CFURLProtectionSpaceReceivesCredentialSecurely(NULL));

        NSURLProtectionSpace *httpProxy = [[[NSURLProtectionSpace alloc]
            initWithProxyHost:@"proxy.test"
                         port:8080
                         type:NSURLProtectionSpaceHTTPProxy
                        realm:@"p"
         authenticationMethod:NSURLAuthenticationMethodHTTPBasic] autorelease];
        NSURLProtectionSpace *httpsProxy = [[[NSURLProtectionSpace alloc]
            initWithProxyHost:@"proxy.test"
                         port:8443
                         type:NSURLProtectionSpaceHTTPSProxy
                        realm:@"p"
         authenticationMethod:NSURLAuthenticationMethodHTTPBasic] autorelease];
        NSURLProtectionSpace *digestProxy = [[[NSURLProtectionSpace alloc]
            initWithProxyHost:@"proxy.test"
                         port:8080
                         type:NSURLProtectionSpaceHTTPProxy
                        realm:@"p"
         authenticationMethod:NSURLAuthenticationMethodHTTPDigest] autorelease];
        check("a proxy is secure by its scheme only, also an HTTPS proxy",
              [httpProxy isProxy] && ![httpProxy receivesCredentialSecurely]
              && [httpProxy serverTrust] == NULL && [httpProxy distinguishedNames] == nil
              && [httpsProxy isProxy] && ![httpsProxy receivesCredentialSecurely]
              && [httpsProxy serverTrust] == NULL && [httpsProxy distinguishedNames] == nil
              && [digestProxy receivesCredentialSecurely]);

        CFURLAuthChallengeRef cfChallenge = CFURLAuthChallengeCreateWithCFHTTPAuthentication(kCFAllocatorDefault, NULL);
        check("CFURLAuthChallenge getters return NULL/0 without trapping",
              cfChallenge != NULL
              && CFURLAuthChallengeGetProtectionSpace(cfChallenge) == NULL
              && CFURLAuthChallengeGetCredential(cfChallenge) == NULL
              && CFURLAuthChallengeGetResponse(cfChallenge) == NULL
              && CFURLAuthChallengeGetPreviousFailureCount(cfChallenge) == 0
              && CFURLAuthChallengeGetError(cfChallenge) == NULL);
        if (cfChallenge != NULL)
        {
            CFRelease(cfChallenge);
        }

        check("NSURLAuthenticationChallenge supportsSecureCoding returns YES",
              [NSURLAuthenticationChallenge supportsSecureCoding]);

        NSURLProtectionSpace *space = [[[NSURLProtectionSpace alloc]
            initWithHost:@"auth.test"
                    port:443
                protocol:NSURLProtectionSpaceHTTPS
                   realm:@"restricted"
    authenticationMethod:NSURLAuthenticationMethodHTTPBasic] autorelease];
        NSURLCredential *cred = [NSURLCredential credentialWithUser:@"alice"
                                                           password:@"secret"
                                                        persistence:NSURLCredentialPersistenceForSession];
        NSHTTPURLResponse *resp = [[[NSHTTPURLResponse alloc]
            initWithURL:[NSURL URLWithString:@"https://auth.test/"]
             statusCode:401
            HTTPVersion:@"HTTP/1.1"
           headerFields:@{ @"WWW-Authenticate": @"Basic realm=\"restricted\"" }] autorelease];
        // NSError does not yet adopt NSSecureCoding in darling-corefoundation, so pass nil here.
        NSURLAuthenticationChallenge *challenge = [[[NSURLAuthenticationChallenge alloc]
            initWithProtectionSpace:space
                 proposedCredential:cred
               previousFailureCount:2
                    failureResponse:resp
                              error:nil
                             sender:nil] autorelease];

        NSError *archErr = nil;
        NSData *data = [NSKeyedArchiver archivedDataWithRootObject:challenge
                                             requiringSecureCoding:YES
                                                             error:&archErr];
        check("NSURLAuthenticationChallenge secure-archives without error", data != nil && archErr == nil);

        NSError *unarchErr = nil;
        NSURLAuthenticationChallenge *decoded = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSURLAuthenticationChallenge class]
                                                                                  fromData:data
                                                                                     error:&unarchErr];
        NSHTTPURLResponse *decodedResp = (NSHTTPURLResponse *)[decoded failureResponse];
        check("NSURLAuthenticationChallenge secure-unarchives with NSHTTPURLResponse and matching fields",
              decoded != nil && unarchErr == nil
              && [decoded previousFailureCount] == 2
              && [[decoded protectionSpace] isEqual:space]
              && [[[decoded proposedCredential] user] isEqualToString:@"alice"]
              && [decodedResp isKindOfClass:[NSHTTPURLResponse class]]
              && [decodedResp statusCode] == 401
              && [[[decodedResp allHeaderFields] objectForKey:@"WWW-Authenticate"] isEqualToString:@"Basic realm=\"restricted\""]
              && [decoded error] == nil
              && [decoded sender] == nil);

        NonKeyedTestCoder *nonKeyed = [[[NonKeyedTestCoder alloc] init] autorelease];
        BOOL raised = NO;
        @try
        {
            [challenge encodeWithCoder:nonKeyed];
        }
        @catch (NSException *ex)
        {
            raised = [[ex name] isEqualToString:NSInvalidArchiveOperationException];
        }
        NSURLAuthenticationChallenge *badDecoded = [[NSURLAuthenticationChallenge alloc] initWithCoder:nonKeyed];
        check("non-keyed coder raises on encode and returns nil on decode", raised && badDecoded == nil);
    }

    printf("%s\n", failures == 0 ? "ALL PASSED" : "FAILED");
    return failures != 0;
}
