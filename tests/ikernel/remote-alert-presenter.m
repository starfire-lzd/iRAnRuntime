// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-services/carplay-prompt/remote-alert.m"
#include <assert.h>
#include <stdlib.h>

static void waitFor(dispatch_semaphore_t event) {
    assert(dispatch_semaphore_wait(event, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
}
static void remainsPending(dispatch_semaphore_t event) {
    assert(dispatch_semaphore_wait(event, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0);
}
@interface AlertObserver : NSObject <RuntimeRemoteAlertObserver>
@property(nonatomic, strong) dispatch_semaphore_t dismissed;
@end
@implementation AlertObserver
- (void)remoteAlertDidDismiss:(NSString *)identifier error:(NSError *)error {
    (void)identifier;
    (void)error;
    dispatch_semaphore_signal(self.dismissed);
}
@end

int main(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool {
            dispatch_semaphore_t presented = dispatch_semaphore_create(0);
            dispatch_semaphore_t dismissed = dispatch_semaphore_create(0);
            dispatch_semaphore_t replied = dispatch_semaphore_create(0);
            __block uint32_t token;
            dispatch_sync(alertQueue(), ^{
                activeDelegate = [RuntimeAlertListener new];
                activeDelegate.connections = [NSMutableSet new];
                activeDelegate.available = ^{ return YES; };
                activeDelegate.present = ^(uint32_t value) { token = value; dispatch_semaphore_signal(presented); };
                activeDelegate.dismiss = ^(uint32_t value) { assert(value == token); dispatch_semaphore_signal(dismissed); };
            });
            NSXPCListener *listener = [NSXPCListener anonymousListener];
            listener.delegate = activeDelegate;
            [listener resume];
            NSXPCConnection *client = [[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
            client.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeRemoteAlertPresenter)];
            client.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeRemoteAlertObserver)];
            AlertObserver *observer = [AlertObserver new];
            observer.dismissed = dispatch_semaphore_create(0);
            client.exportedObject = observer;
            [client resume];
            id<RuntimeRemoteAlertPresenter> proxy = [client remoteObjectProxyWithErrorHandler:^(NSError *error) { NSLog(@"%@", error); abort(); }];
            void (^success)(BOOL, NSError *) = ^(BOOL shown, NSError *error) {
                assert(shown && !error); dispatch_semaphore_signal(replied);
            };
            void (^failure)(BOOL, NSError *) = ^(BOOL shown, NSError *error) {
                assert(!shown && error); dispatch_semaphore_signal(replied);
            };
            [proxy activateRemoteAlert:@"first" configuration:@{} reply:success];
            waitFor(presented);
            runtime_prompt_alert_shown(token, YES);
            remainsPending(replied);
            runtime_prompt_alert_ready(YES, nil);
            waitFor(replied);
            [proxy invalidateRemoteAlert:@"first"];
            waitFor(dismissed);
            waitFor(observer.dismissed);

            uint32_t previous = token;
            [proxy activateRemoteAlert:@"second" configuration:@{} reply:success];
            waitFor(presented);
            assert(previous != token);
            runtime_prompt_alert_shown(token, YES);
            remainsPending(replied);
            runtime_prompt_alert_ready(YES, nil);
            waitFor(replied);
            runtime_prompt_alert_disconnect();
            waitFor(dismissed);
            waitFor(observer.dismissed);

            [proxy activateRemoteAlert:@"failed" configuration:@{} reply:failure];
            waitFor(presented);
            runtime_prompt_alert_ready(YES, nil);
            remainsPending(replied);
            runtime_prompt_alert_shown(token, NO);
            waitFor(replied);
            waitFor(dismissed);
            waitFor(observer.dismissed);

            [proxy activateRemoteAlert:@"disconnected" configuration:@{} reply:failure];
            waitFor(presented);
            runtime_prompt_alert_disconnect();
            waitFor(replied);
            waitFor(dismissed);
            waitFor(observer.dismissed);

            [proxy activateRemoteAlert:@"peer-closed" configuration:@{} reply:success];
            waitFor(presented);
            runtime_prompt_alert_ready(YES, nil);
            runtime_prompt_alert_shown(token, YES);
            waitFor(replied);
            [client invalidate];
            waitFor(dismissed);
            [listener invalidate];
            runtime_prompt_alert_stop();
            puts("remote alert anonymous XPC: passed");
            exit(0);
        }
    });
    dispatch_main();
}
