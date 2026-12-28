//
//  NSURLCredentialStorage.m
//  Foundation
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <Foundation/NSURLCredentialStorage.h>
#import <Foundation/NSURLCredential.h>
#import <Foundation/NSURLProtectionSpace.h>
#import <objc/runtime.h>

NSString *const NSURLCredentialStorageChangedNotification = @"NSURLCredentialStorageChangedNotification";

// The credentials of one storage live in a state object attached to it, so that subclasses (which the documentation
// allows) get their own store and the i386 legacy Objective-C ABI sees no ivars in the Foundation header.
@interface __NSURLCredentialStorageState : NSObject
{
@public
    // protection space -> (user name -> credential)
    NSMutableDictionary *credentials;
    // protection space -> default credential
    NSMutableDictionary *defaults;
}
@end

@implementation __NSURLCredentialStorageState

- (id)init
{
    if ((self = [super init]) != nil)
    {
        credentials = [[NSMutableDictionary alloc] init];
        defaults = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (void)dealloc
{
    [credentials release];
    [defaults release];
    [super dealloc];
}

@end

static const char kStateKey;

static __NSURLCredentialStorageState *stateOf(NSURLCredentialStorage *storage)
{
    return objc_getAssociatedObject(storage, &kStateKey);
}

// Credentials are kept in memory only. NSURLCredentialPersistencePermanent asks for the keychain, which this
// storage does not use: a permanent credential lasts as long as the process, like a session one.
// A credential with NSURLCredentialPersistenceNone is for a single request and is not stored (URLCredential
// overview). GUESS: a credential with no user name (identity, trust) cannot be keyed by user name and is not
// stored either; the documentation does not say.
static BOOL isStorable(NSURLCredential *credential)
{
    return credential.user != nil && credential.persistence != NSURLCredentialPersistenceNone;
}

@implementation NSURLCredentialStorage

+ (NSURLCredentialStorage *)sharedCredentialStorage
{
    static __CFOnceToken once;
    static NSURLCredentialStorage *shared;
    CF_ONCE_BEGIN(once)
        shared = [[NSURLCredentialStorage alloc] init];
    CF_ONCE_END(once);
    return shared;
}

- (id)init
{
    if ((self = [super init]) != nil)
    {
        __NSURLCredentialStorageState *state = [[__NSURLCredentialStorageState alloc] init];
        objc_setAssociatedObject(self, &kStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [state release];
    }
    return self;
}

// Adds the credential to the space's set, replacing one with the same user name (documented on
// setCredential:forProtectionSpace:). Returns whether the set or the default changed. The caller holds the lock.
- (BOOL)_addLocked:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space state:(__NSURLCredentialStorageState *)state
{
    NSMutableDictionary *byUser = [state->credentials objectForKey:space];
    if (byUser == nil)
    {
        byUser = [NSMutableDictionary dictionary];
        [state->credentials setObject:byUser forKey:space];
    }
    BOOL changed = ![[byUser objectForKey:credential.user] isEqual:credential];
    if (changed)
    {
        [byUser setObject:credential forKey:credential.user];
    }
    // QUIRK: a credential becomes the default of a space that has none, also when it was stored there before, and one for
    // the default's user takes its place. Evidence: black-box observation on macOS 26.7.3 (tier 2).
    // Test: tests/cfurlcredential.m.
    NSURLCredential *currentDefault = [state->defaults objectForKey:space];
    if (currentDefault == nil || (changed && [currentDefault.user isEqual:credential.user]))
    {
        [state->defaults setObject:credential forKey:space];
        changed = YES;
    }
    return changed;
}

// GUESS: the notification is also posted when only the default credential changes; the documentation says it is
// posted when the set of stored credentials changes.
- (void)_postChange
{
    [[NSNotificationCenter defaultCenter] postNotificationName:NSURLCredentialStorageChangedNotification object:self];
}

- (NSDictionary *)credentialsForProtectionSpace:(NSURLProtectionSpace *)space
{
    __NSURLCredentialStorageState *state = stateOf(self);
    @synchronized (state)
    {
        // GUESS: nil, not an empty dictionary, when the space has no credentials (the Swift API is optional).
        return [[[state->credentials objectForKey:space] copy] autorelease];
    }
}

- (NSDictionary *)allCredentials
{
    __NSURLCredentialStorageState *state = stateOf(self);
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    @synchronized (state)
    {
        for (NSURLProtectionSpace *space in state->credentials)
        {
            [all setObject:[[[state->credentials objectForKey:space] copy] autorelease] forKey:space];
        }
    }
    return all;
}

- (void)setCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space
{
    if (credential == nil || space == nil || !isStorable(credential))
    {
        return;
    }
    __NSURLCredentialStorageState *state = stateOf(self);
    BOOL changed = NO;
    @synchronized (state)
    {
        changed = [self _addLocked:credential forProtectionSpace:space state:state];
    }
    if (changed)
    {
        [self _postChange];
    }
}

- (void)removeCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space
{
    if (credential == nil || space == nil || credential.user == nil)
    {
        return;
    }
    __NSURLCredentialStorageState *state = stateOf(self);
    BOOL changed = NO;
    @synchronized (state)
    {
        NSMutableDictionary *byUser = [state->credentials objectForKey:space];
        // GUESS: the credential to remove is identified by its user name.
        if ([byUser objectForKey:credential.user] != nil)
        {
            [byUser removeObjectForKey:credential.user];
            if (byUser.count == 0)
            {
                [state->credentials removeObjectForKey:space];
            }
            changed = YES;
        }
        // QUIRK: removing the default credential leaves the space without one, even if it has others.
        // Evidence: black-box observation on macOS 26.7.3 (tier 2). Test: tests/cfurlcredential.m.
        NSURLCredential *currentDefault = [state->defaults objectForKey:space];
        if (currentDefault != nil && [currentDefault.user isEqual:credential.user])
        {
            [state->defaults removeObjectForKey:space];
            changed = YES;
        }
    }
    if (changed)
    {
        [self _postChange];
    }
}

- (NSURLCredential *)defaultCredentialForProtectionSpace:(NSURLProtectionSpace *)space
{
    __NSURLCredentialStorageState *state = stateOf(self);
    @synchronized (state)
    {
        return [[[state->defaults objectForKey:space] retain] autorelease];
    }
}

// If the storage does not contain the credential in the space it is added (documented on
// setDefaultCredential:forProtectionSpace:), replacing one with the same user name as set does.
// QUIRK: nil leaves the space without a default and its credentials as they are.
// Evidence: black-box observation on macOS 26.7.3 (tier 2). Test: tests/cfurlcredential.m.
- (void)setDefaultCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space
{
    if (space == nil || (credential != nil && !isStorable(credential)))
    {
        return;
    }
    __NSURLCredentialStorageState *state = stateOf(self);
    BOOL changed = NO;
    @synchronized (state)
    {
        if (credential == nil)
        {
            changed = [state->defaults objectForKey:space] != nil;
            [state->defaults removeObjectForKey:space];
        }
        else
        {
            changed = [self _addLocked:credential forProtectionSpace:space state:state];
            if (![[state->defaults objectForKey:space] isEqual:credential])
            {
                [state->defaults setObject:credential forKey:space];
                changed = YES;
            }
        }
    }
    if (changed)
    {
        [self _postChange];
    }
}

// Documented: without the RemoveSynchronizableCredentials option, a synchronizable credential is not removed. The key
// check comes with the constant, so no caller can ask yet. GUESS: the credential passed in says what it is.
- (void)removeCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space options:(NSDictionary *)options
{
    if (credential.persistence != NSURLCredentialPersistenceSynchronizable)
    {
        [self removeCredential:credential forProtectionSpace:space];
    }
}

// GUESS: the task forms ignore the task and go through the methods without it, so a subclass that overrides only an
// older form still sees every call. In this class no older form calls a newer one, so this does not recurse.
- (void)removeCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space options:(NSDictionary *)options task:(NSURLSessionTask *)task
{
    [self removeCredential:credential forProtectionSpace:space options:options];
}

#if __BLOCKS__
// GUESS: the handlers are called before the method returns, on the calling thread, as the cookie storage does.
- (void)getCredentialsForProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task completionHandler:(void (^)(NSDictionary *))completionHandler
{
    if (completionHandler != nil)
    {
        completionHandler([self credentialsForProtectionSpace:space]);
    }
}

- (void)getDefaultCredentialForProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task completionHandler:(void (^)(NSURLCredential *))completionHandler
{
    if (completionHandler != nil)
    {
        completionHandler([self defaultCredentialForProtectionSpace:space]);
    }
}
#endif /* __BLOCKS__ */

- (void)setCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task
{
    [self setCredential:credential forProtectionSpace:space];
}

- (void)setDefaultCredential:(NSURLCredential *)credential forProtectionSpace:(NSURLProtectionSpace *)space task:(NSURLSessionTask *)task
{
    [self setDefaultCredential:credential forProtectionSpace:space];
}

// SPI: a storage of its own, separate from the shared one and from every other.
// Darling keeps no credentials on disk, so the identifier names nothing and a
// storage that isn't private is the same as a private one.
- (id)_initWithIdentifier:(NSString *)identifier private:(bool)isPrivate
{
    return [self init];
}

@end
