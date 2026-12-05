#import <Foundation/Foundation.h>

int main(void)
{
    @autoreleasepool {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
        NSOperationQueue *delegateQueue = [[NSOperationQueue alloc] init];
        [delegateQueue setMaxConcurrentOperationCount:1];
        id <NSURLSessionDelegate> delegate = (id <NSURLSessionDelegate>)[[[NSObject alloc] init] autorelease];
        NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:delegate delegateQueue:delegateQueue];
        if (![session isKindOfClass:[NSURLSession class]])
        {
            [delegateQueue release];
            return 1;
        }
        if (![session respondsToSelector:@selector(invalidateAndCancel)])
        {
            [delegateQueue release];
            return 2;
        }
        NSOperationQueue *actualQueue = [session delegateQueue];
        if (actualQueue == nil)
        {
            [delegateQueue release];
            return 3;
        }
        if ([actualQueue isKindOfClass:[NSURLSessionConfiguration class]])
        {
            [delegateQueue release];
            return 4;
        }
        if (![actualQueue isKindOfClass:[NSOperationQueue class]])
        {
            [delegateQueue release];
            return 5;
        }
        if (actualQueue != delegateQueue)
        {
            [delegateQueue release];
            return 6;
        }
        if (![[session configuration] isKindOfClass:[NSURLSessionConfiguration class]])
        {
            [delegateQueue release];
            return 7;
        }
        if ([session delegate] != delegate)
        {
            [delegateQueue release];
            return 8;
        }
        [session setSessionDescription:@"queue-probe"];
        if (![[session sessionDescription] isEqualToString:@"queue-probe"])
        {
            [delegateQueue release];
            return 9;
        }

        NSURLSession *sharedSession = [NSURLSession sharedSession];
        if (![sharedSession isKindOfClass:[NSURLSession class]] || [NSURLSession sharedSession] != sharedSession)
        {
            [delegateQueue release];
            return 10;
        }
        [delegateQueue release];
        return 0;
    }
}
