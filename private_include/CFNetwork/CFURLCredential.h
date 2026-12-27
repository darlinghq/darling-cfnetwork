#ifndef __CFURLCREDENTIAL__
#define __CFURLCREDENTIAL__

#include <CoreFoundation/CoreFoundation.h>
#include "CFURLProtectionSpace.h"

#if PRAGMA_ONCE
#pragma once
#endif

__BEGIN_DECLS

// The names of WebKit's callers (AuthenticationCF.cpp and CredentialStorageCFNet.cpp of Safari 601.1.46). The
// numbers are one above those of NSURLCredentialPersistence.
typedef CF_ENUM(UInt32, CFURLCredentialPersistence) {
    kCFURLCredentialPersistenceNone = 1,
    kCFURLCredentialPersistenceForSession,
    kCFURLCredentialPersistencePermanent,
    kCFURLCredentialPersistenceSynchronizable,
};

typedef struct _CFURLCredential *CFURLCredentialRef;
typedef struct _CFURLCredentialStorage *CFURLCredentialStorageRef;

// GUESS: the fourth argument was only ever seen to be 0; it is ignored.
CFURLCredentialRef CFURLCredentialCreate(CFAllocatorRef allocator, CFStringRef user, CFStringRef password, CFTypeRef unused, CFURLCredentialPersistence persistence);
CFStringRef CFURLCredentialGetUsername(CFURLCredentialRef credential);
CFStringRef CFURLCredentialCopyPassword(CFURLCredentialRef credential);
Boolean CFURLCredentialContainsPassword(CFURLCredentialRef credential);
CFURLCredentialPersistence CFURLCredentialGetPersistence(CFURLCredentialRef credential);

CFURLCredentialStorageRef CFURLCredentialStorageCreate(CFAllocatorRef allocator);
CFDictionaryRef CFURLCredentialStorageCopyCredentialsForProtectionSpace(CFURLCredentialStorageRef storage, CFURLProtectionSpaceRef space);
CFURLCredentialRef CFURLCredentialStorageCopyDefaultCredentialForProtectionSpace(CFURLCredentialStorageRef storage, CFURLProtectionSpaceRef space);
void CFURLCredentialStorageSetCredentialForProtectionSpace(CFURLCredentialStorageRef storage, CFURLCredentialRef credential, CFURLProtectionSpaceRef space);
void CFURLCredentialStorageSetDefaultCredentialForProtectionSpace(CFURLCredentialStorageRef storage, CFURLCredentialRef credential, CFURLProtectionSpaceRef space);

__END_DECLS

#endif
