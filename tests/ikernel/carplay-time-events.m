// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-carplay-service/main.m"

static dispatch_semaphore_t gate, done;
static NSUInteger expected;

@interface ACCCarPlayService : NSObject
@end

@implementation ACCCarPlayService
- (void)carPlaySendConnectionTimeEvent:(NSUInteger)event
                       connectionType:(NSUInteger)kind
                            eventTime:(NSDate *)time
                            withReply:(RTTimeReply)reply {
    // Hold the first event until the caller has submitted the whole batch.
    if (event == 0 && dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) {
        abort();
    }
    if (expected++ != event || kind != 4 || time.timeIntervalSince1970 != event) abort();
    NSError *error = event == 0 ? nil : [NSError errorWithDomain:@"test" code:event userInfo:nil];
    reply(error == nil, error);
}
@end

int main(void) {
    @autoreleasepool {
        gate = dispatch_semaphore_create(0);
        done = dispatch_semaphore_create(0);
        ACCCarPlayService *service = [ACCCarPlayService new];
        for (NSUInteger i = 0; i < 5; i++) {
            NSDate *time = [NSDate dateWithTimeIntervalSince1970:i];
            [service carPlaySendConnectionTimeEvent:i connectionType:4 eventTime:time
                                         withReply:^(BOOL ok, NSError *error) {
                if (ok != (i == 0) || error.code != (NSInteger)i) abort();
                dispatch_semaphore_signal(done);
            }];
        }
        dispatch_semaphore_signal(gate);
        for (int i = 0; i < 5; i++) {
            if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) return 1;
        }
    }
    return 0;
}
