#import <Foundation/NSURLRequest.h>
#import <Foundation/NSCoder.h>
#import <Foundation/NSSet.h>
#import <Foundation/NSURL.h>
#import <CFNetwork/CFURLRequest.h>

@interface NSURLRequest ()
+ (NSTimeInterval)defaultTimeoutInterval;
- (id)_initWithCFURLRequest:(CFURLRequestRef)req;
- (CFURLRequestRef)_CFURLRequest;
@end

CF_PRIVATE
@interface NSURLRequestInternal : NSObject {
@public
    CFURLRequestRef request;
}

- (void)dealloc;

@end

// The classes to decode a URL inside a request or response with. An archiver's delegate may have written another
// class in place of the URL (WebKit writes an NSURL subclass), which a strict unarchiver accepts only by name, so
// the classes the caller allowed for the enclosing object are accepted too. The result must still be an NSURL.
static inline NSSet *NSURLArchiveClasses(NSCoder *coder)
{
    NSSet *classes = [NSSet setWithObject:[NSURL class]];
    NSSet *allowed = [coder allowedClasses];
    return allowed != nil ? [classes setByAddingObjectsFromSet:allowed] : classes;
}
