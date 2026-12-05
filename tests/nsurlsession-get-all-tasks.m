#import <Foundation/Foundation.h>

static BOOL waitForTasks(NSURLSession *session, NSArray **tasks, NSOperationQueue *expectedQueue, BOOL *callbackUsedExpectedQueue)
{
    NSCondition *condition = [[NSCondition alloc] init];
    __block BOOL completed = NO;
    __block BOOL usedExpectedQueue = NO;
    __block NSArray *result = nil;

    [session getAllTasksWithCompletionHandler:^(NSArray *sessionTasks) {
        [condition lock];
        result = [sessionTasks copy];
        usedExpectedQueue = expectedQueue == nil || [NSOperationQueue currentQueue] == expectedQueue;
        completed = YES;
        [condition signal];
        [condition unlock];
    }];

    [condition lock];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    while (!completed && [condition waitUntilDate:deadline])
    {
    }
    BOOL receivedCallback = completed;
    [condition unlock];
    [condition release];

    if (callbackUsedExpectedQueue != NULL)
    {
        *callbackUsedExpectedQueue = usedExpectedQueue;
    }

    if (receivedCallback)
    {
        *tasks = [result autorelease];
    }
    else
    {
        [result release];
    }
    return receivedCallback;
}

int main(void)
{
    @autoreleasepool {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
        NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
        NSArray *tasks = nil;
        if (!waitForTasks(session, &tasks, nil, NULL) || [tasks count] != 0)
        {
            return 1;
        }

        NSURLSessionDataTask *task = [session dataTaskWithURL:[NSURL URLWithString:@"http://127.0.0.1/"]];
        if (!waitForTasks(session, &tasks, nil, NULL) || [tasks count] != 1 || [tasks objectAtIndex:0] != task)
        {
            return 2;
        }

        [task cancel];
        if (!waitForTasks(session, &tasks, nil, NULL) || [tasks count] != 0)
        {
            return 3;
        }

        NSOperationQueue *delegateQueue = [[NSOperationQueue alloc] init];
        [delegateQueue setMaxConcurrentOperationCount:1];
        NSURLSession *queuedSession = [NSURLSession sessionWithConfiguration:configuration delegate:nil delegateQueue:delegateQueue];
        if ([queuedSession delegateQueue] != delegateQueue)
        {
            [delegateQueue release];
            return 4;
        }
        BOOL callbackUsedExpectedQueue = NO;
        if (!waitForTasks(queuedSession, &tasks, delegateQueue, &callbackUsedExpectedQueue))
        {
            [delegateQueue release];
            return 5;
        }
        if (!callbackUsedExpectedQueue)
        {
            [delegateQueue release];
            return 6;
        }
        [delegateQueue release];
    }
    return 0;
}
