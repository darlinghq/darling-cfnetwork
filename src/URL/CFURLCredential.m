//
//  CFURLCredential.m
//  CFNetwork
//
//  Copyright (c) 2026 Darling developers
//

// The C interface to credentials and their storage. A CFURLCredentialRef is an NSURLCredential and the storage is
// the shared NSURLCredentialStorage, so both interfaces see the same credentials.
// QUIRK: there is one storage, which every call of CFURLCredentialStorageCreate returns.
// Evidence: black-box observation on macOS 26.7.3 (tier 2). Test: tests/cfurlcredential.m.

#import <Foundation/Foundation.h>
#import <CFNetwork/CFURLCredential.h>
#import "NSURLProtectionSpaceInternal.h"

static NSURLCredentialPersistence toNS(CFURLCredentialPersistence persistence)
{
    return (NSURLCredentialPersistence)((NSInteger)persistence - 1);
}

static NSURLProtectionSpace *spaceOf(CFURLProtectionSpaceRef space)
{
    return space != NULL ? [[[NSURLProtectionSpace alloc] _initWithCFURLProtectionSpace:space] autorelease] : nil;
}

CFURLCredentialRef CFURLCredentialCreate(CFAllocatorRef allocator, CFStringRef user, CFStringRef password, CFTypeRef unused, CFURLCredentialPersistence persistence)
{
    return (CFURLCredentialRef)[[NSURLCredential alloc] initWithUser:(NSString *)user password:(NSString *)password persistence:toNS(persistence)];
}

CFStringRef CFURLCredentialGetUsername(CFURLCredentialRef credential)
{
    return (CFStringRef)[(NSURLCredential *)credential user];
}

CFStringRef CFURLCredentialCopyPassword(CFURLCredentialRef credential)
{
    return (CFStringRef)[[(NSURLCredential *)credential password] copy];
}

Boolean CFURLCredentialContainsPassword(CFURLCredentialRef credential)
{
    return [(NSURLCredential *)credential hasPassword];
}

CFURLCredentialPersistence CFURLCredentialGetPersistence(CFURLCredentialRef credential)
{
    return (CFURLCredentialPersistence)((NSInteger)[(NSURLCredential *)credential persistence] + 1);
}

CFURLCredentialStorageRef CFURLCredentialStorageCreate(CFAllocatorRef allocator)
{
    return (CFURLCredentialStorageRef)[[NSURLCredentialStorage sharedCredentialStorage] retain];
}

CFDictionaryRef CFURLCredentialStorageCopyCredentialsForProtectionSpace(CFURLCredentialStorageRef storage, CFURLProtectionSpaceRef space)
{
    @autoreleasepool
    {
        return (CFDictionaryRef)[[(NSURLCredentialStorage *)storage credentialsForProtectionSpace:spaceOf(space)] retain];
    }
}

CFURLCredentialRef CFURLCredentialStorageCopyDefaultCredentialForProtectionSpace(CFURLCredentialStorageRef storage, CFURLProtectionSpaceRef space)
{
    @autoreleasepool
    {
        return (CFURLCredentialRef)[[(NSURLCredentialStorage *)storage defaultCredentialForProtectionSpace:spaceOf(space)] retain];
    }
}

void CFURLCredentialStorageSetCredentialForProtectionSpace(CFURLCredentialStorageRef storage, CFURLCredentialRef credential, CFURLProtectionSpaceRef space)
{
    @autoreleasepool
    {
        [(NSURLCredentialStorage *)storage setCredential:(NSURLCredential *)credential forProtectionSpace:spaceOf(space)];
    }
}

void CFURLCredentialStorageSetDefaultCredentialForProtectionSpace(CFURLCredentialStorageRef storage, CFURLCredentialRef credential, CFURLProtectionSpaceRef space)
{
    @autoreleasepool
    {
        [(NSURLCredentialStorage *)storage setDefaultCredential:(NSURLCredential *)credential forProtectionSpace:spaceOf(space)];
    }
}
