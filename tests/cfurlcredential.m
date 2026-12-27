// The C interface to credentials and their storage:
// - a credential gives back its user name, password and persistence, and NULL for what it lacks;
// - credentials are equal when all three are;
// - there is one storage, shared with NSURLCredentialStorage, and a credential that is not to be kept is not kept;
// - the first credential of a space is its default until another is set or it is removed; NULL clears the default;
// - the numbers for the kind of server and the authentication scheme, as NSURLProtectionSpace reads them.
// The functions are private, so they are declared here.
#import <Foundation/Foundation.h>
#import <CFNetwork/CFNetwork.h>
#include <stdio.h>

typedef struct _CFURLCredential *CFURLCredentialRef;
typedef struct _CFURLCredentialStorage *CFURLCredentialStorageRef;
typedef const struct _CFURLProtectionSpace *CFURLProtectionSpaceRef;

extern CFURLProtectionSpaceRef CFURLProtectionSpaceCreate(CFAllocatorRef, CFStringRef host, CFIndex port, UInt32 type, CFStringRef realm, UInt32 scheme);
extern CFURLCredentialRef CFURLCredentialCreate(CFAllocatorRef, CFStringRef user, CFStringRef password, CFTypeRef, UInt32 persistence);
extern CFStringRef CFURLCredentialGetUsername(CFURLCredentialRef);
extern CFStringRef CFURLCredentialCopyPassword(CFURLCredentialRef);
extern Boolean CFURLCredentialContainsPassword(CFURLCredentialRef);
extern UInt32 CFURLCredentialGetPersistence(CFURLCredentialRef);
extern CFURLCredentialStorageRef CFURLCredentialStorageCreate(CFAllocatorRef);
extern CFDictionaryRef CFURLCredentialStorageCopyCredentialsForProtectionSpace(CFURLCredentialStorageRef, CFURLProtectionSpaceRef);
extern CFURLCredentialRef CFURLCredentialStorageCopyDefaultCredentialForProtectionSpace(CFURLCredentialStorageRef, CFURLProtectionSpaceRef);
extern void CFURLCredentialStorageSetCredentialForProtectionSpace(CFURLCredentialStorageRef, CFURLCredentialRef, CFURLProtectionSpaceRef);
extern void CFURLCredentialStorageSetDefaultCredentialForProtectionSpace(CFURLCredentialStorageRef, CFURLCredentialRef, CFURLProtectionSpaceRef);

@interface NSURLProtectionSpace (Private)
- (id)_initWithCFURLProtectionSpace:(CFURLProtectionSpaceRef)space;
@end

enum { PersistenceNone = 1, PersistenceForSession = 2 };

static int failures;
#define CHECK(cond, what) do { if (!(cond)) { printf("FAIL: %s\n", what); failures++; } else printf("PASS: %s\n", what); } while (0)

static BOOL same(CFTypeRef value, NSString *expected)
{
    return value == NULL ? expected == nil : [(id)value isEqual:expected];
}

static CFURLCredentialRef credential(NSString *user, NSString *password, UInt32 persistence)
{
    return (CFURLCredentialRef)[(id)CFURLCredentialCreate(NULL, (CFStringRef)user, (CFStringRef)password, NULL, persistence) autorelease];
}

static CFURLProtectionSpaceRef space(NSString *host, UInt32 type, UInt32 scheme)
{
    return (CFURLProtectionSpaceRef)[(id)CFURLProtectionSpaceCreate(NULL, (CFStringRef)host, 80, type, CFSTR("realm"), scheme) autorelease];
}

static void testCredential(void)
{
    CFURLCredentialRef full = credential(@"user", @"secret", PersistenceForSession);
    CHECK(same(CFURLCredentialGetUsername(full), @"user"), "user name");
    CHECK(same([(id)CFURLCredentialCopyPassword(full) autorelease], @"secret"), "password");
    CHECK(CFURLCredentialContainsPassword(full), "has a password");
    BOOL kept = YES;
    for (UInt32 i = 1; i <= 4; i++)
        kept = kept && CFURLCredentialGetPersistence(credential(@"user", @"secret", i)) == i;
    CHECK(kept, "persistence");
    CFURLCredentialRef noPassword = credential(@"user", nil, PersistenceForSession);
    CHECK(CFURLCredentialCopyPassword(noPassword) == NULL && !CFURLCredentialContainsPassword(noPassword), "no password");
    CHECK(CFURLCredentialContainsPassword(credential(@"user", @"", PersistenceForSession)), "an empty password is one");
    CHECK(CFURLCredentialGetUsername(credential(nil, @"secret", PersistenceForSession)) == NULL, "no user name");
    CHECK(CFEqual(full, credential(@"user", @"secret", PersistenceForSession)), "equal");
    CHECK(!CFEqual(full, credential(@"user", @"other", PersistenceForSession)), "another password is not equal");
    CHECK(!CFEqual(full, credential(@"user", @"secret", PersistenceNone)), "another persistence is not equal");
}

static void testNumbers(void)
{
    NSArray *methods = @[NSURLAuthenticationMethodDefault, NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                         NSURLAuthenticationMethodHTMLForm, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate,
                         NSURLAuthenticationMethodClientCertificate, NSURLAuthenticationMethodServerTrust];
    NSArray *protocols = @[@"http", @"https", @"ftp", @"ftps", @"http", @"https", @"ftp"];
    BOOL schemes = YES, types = YES;
    for (UInt32 i = 1; i <= 8; i++)
    {
        NSURLProtectionSpace *byScheme = [[[NSURLProtectionSpace alloc] _initWithCFURLProtectionSpace:space(@"numbers.example", 1, i)] autorelease];
        schemes = schemes && [byScheme.authenticationMethod isEqual:[methods objectAtIndex:i - 1]];
        NSURLProtectionSpace *byType = [[[NSURLProtectionSpace alloc] _initWithCFURLProtectionSpace:space(@"numbers.example", i, 1)] autorelease];
        types = types && byType.isProxy == (i >= 5) && (i == 8 ? [byType.proxyType isEqual:NSURLProtectionSpaceSOCKSProxy]
                                                               : [byType.protocol isEqual:[protocols objectAtIndex:i - 1]]);
    }
    CHECK(schemes, "numbers of the authentication schemes");
    CHECK(types, "numbers of the server types");
}

static void testStorage(void)
{
    CFURLCredentialStorageRef storage = CFURLCredentialStorageCreate(NULL), second = CFURLCredentialStorageCreate(NULL);
    CHECK(storage == second, "there is one storage");
    CFURLProtectionSpaceRef one = space(@"one.example", 1, 2), two = space(@"two.example", 1, 2);
    CHECK(CFURLCredentialStorageCopyCredentialsForProtectionSpace(storage, one) == NULL, "NULL when it has none");
    CHECK(CFURLCredentialStorageCopyDefaultCredentialForProtectionSpace(storage, one) == NULL, "and no default");
    CFURLCredentialStorageSetCredentialForProtectionSpace(storage, credential(@"user", @"secret", PersistenceNone), one);
    CFURLCredentialStorageSetDefaultCredentialForProtectionSpace(storage, credential(@"user", @"secret", PersistenceNone), one);
    CHECK(CFURLCredentialStorageCopyCredentialsForProtectionSpace(storage, one) == NULL, "one that is not to be kept is not");

    CFURLCredentialRef stored = credential(@"user", @"secret", PersistenceForSession);
    CFURLCredentialStorageSetDefaultCredentialForProtectionSpace(storage, stored, one);
    NSDictionary *all = [(id)CFURLCredentialStorageCopyCredentialsForProtectionSpace(storage, one) autorelease];
    CHECK(all.count == 1 && same(CFURLCredentialGetUsername((CFURLCredentialRef)[all objectForKey:@"user"]), @"user"), "a dictionary by user name");
    CFURLCredentialRef found = (CFURLCredentialRef)[(id)CFURLCredentialStorageCopyDefaultCredentialForProtectionSpace(storage, one) autorelease];
    CHECK(found != NULL && same(CFURLCredentialGetUsername(found), @"user"), "the default one");
    CHECK(CFURLCredentialStorageCopyCredentialsForProtectionSpace(storage, two) == NULL, "nothing for another host");
    CHECK([(id)CFURLCredentialStorageCopyCredentialsForProtectionSpace(storage, space(@"one.example", 1, 1)) autorelease] != nil, "the default scheme finds it too");
    CHECK(CFURLCredentialStorageCopyCredentialsForProtectionSpace(storage, space(@"one.example", 1, 3)) == NULL, "another scheme does not");

    NSURLProtectionSpace *publicOne = [[[NSURLProtectionSpace alloc] initWithHost:@"one.example" port:80 protocol:NSURLProtectionSpaceHTTP realm:@"realm" authenticationMethod:NSURLAuthenticationMethodHTTPBasic] autorelease];
    CHECK([[[NSURLCredentialStorage sharedCredentialStorage] defaultCredentialForProtectionSpace:publicOne].password isEqual:@"secret"], "NSURLCredentialStorage has it");
    CFRelease(storage);
    CFRelease(second);
}

static NSString *defaultFor(CFURLCredentialStorageRef storage, CFURLProtectionSpaceRef where)
{
    CFURLCredentialRef found = (CFURLCredentialRef)[(id)CFURLCredentialStorageCopyDefaultCredentialForProtectionSpace(storage, where) autorelease];
    return found ? [NSString stringWithFormat:@"%@/%@", (id)CFURLCredentialGetUsername(found), [(id)CFURLCredentialCopyPassword(found) autorelease]] : nil;
}

static NSUInteger countFor(CFURLCredentialStorageRef storage, CFURLProtectionSpaceRef where)
{
    return [[(id)CFURLCredentialStorageCopyCredentialsForProtectionSpace(storage, where) autorelease] count];
}

static void testDefault(void)
{
    CFURLCredentialStorageRef storage = CFURLCredentialStorageCreate(NULL);
    CFURLProtectionSpaceRef where = space(@"default.example", 1, 2);
    CFURLCredentialStorageSetCredentialForProtectionSpace(storage, credential(@"b", @"1", PersistenceForSession), where);
    CFURLCredentialStorageSetCredentialForProtectionSpace(storage, credential(@"a", @"2", PersistenceForSession), where);
    CHECK([defaultFor(storage, where) isEqual:@"b/1"], "the first one is the default");
    CFURLCredentialStorageSetDefaultCredentialForProtectionSpace(storage, credential(@"d", @"3", PersistenceForSession), where);
    CHECK([defaultFor(storage, where) isEqual:@"d/3"] && countFor(storage, where) == 3, "until another is set");
    CFURLCredentialStorageSetCredentialForProtectionSpace(storage, credential(@"d", @"4", PersistenceForSession), where);
    CHECK([defaultFor(storage, where) isEqual:@"d/4"] && countFor(storage, where) == 3, "a new password for its user is used");
    CFURLCredentialStorageSetDefaultCredentialForProtectionSpace(storage, NULL, where);
    CHECK(defaultFor(storage, where) == nil && countFor(storage, where) == 3, "NULL clears the default only");
    CFURLCredentialStorageSetCredentialForProtectionSpace(storage, credential(@"a", @"2", PersistenceForSession), where);
    CHECK([defaultFor(storage, where) isEqual:@"a/2"], "then one that is set again is the default");

    NSURLProtectionSpace *publicSpace = [[[NSURLProtectionSpace alloc] _initWithCFURLProtectionSpace:space(@"removed.example", 1, 2)] autorelease];
    NSURLCredentialStorage *shared = [NSURLCredentialStorage sharedCredentialStorage];
    [shared setCredential:[NSURLCredential credentialWithUser:@"a" password:@"1" persistence:NSURLCredentialPersistenceForSession] forProtectionSpace:publicSpace];
    [shared setCredential:[NSURLCredential credentialWithUser:@"b" password:@"2" persistence:NSURLCredentialPersistenceForSession] forProtectionSpace:publicSpace];
    [shared removeCredential:[shared defaultCredentialForProtectionSpace:publicSpace] forProtectionSpace:publicSpace];
    CHECK([shared defaultCredentialForProtectionSpace:publicSpace] == nil && [[shared credentialsForProtectionSpace:publicSpace] count] == 1, "removing the default leaves none");
    CFRelease(storage);
}

int main(void)
{
    @autoreleasepool
    {
        testCredential();
        testNumbers();
        testStorage();
        testDefault();
    }
    printf("%s\n", failures ? "FAILED" : "ALL PASS");
    return failures != 0;
}
