// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

@class TestListener, TestConnection;
@protocol TestListenerDelegate <NSObject>
- (BOOL)listener:(TestListener *)listener shouldAcceptNewConnection:(TestConnection *)connection;
@end
@interface TestConnection : NSObject
@property(nonatomic, strong) id exportedInterface;
@property(nonatomic, strong) id exportedObject;
@property(nonatomic, copy) void (^invalidationHandler)(void);
@property(nonatomic, copy) void (^interruptionHandler)(void);
@property(nonatomic) BOOL resumed, invalidated;
- (void)resume;
- (void)invalidate;
@end
@implementation TestConnection
- (void)resume { self.resumed = YES; }
- (void)invalidate {
    if (self.invalidated) return;
    self.invalidated = YES;
    if (self.invalidationHandler) self.invalidationHandler();
}
@end
@interface TestInterface : NSObject
+ (instancetype)interfaceWithProtocol:(Protocol *)protocol;
@end
@implementation TestInterface
+ (instancetype)interfaceWithProtocol:(Protocol *)protocol { (void)protocol; return [self new]; }
@end
@interface TestListener : NSObject
@property(nonatomic, weak) id<TestListenerDelegate> delegate;
@property(nonatomic, copy) NSString *name;
@property(nonatomic) BOOL resumed, invalidated;
- (instancetype)initWithMachServiceName:(NSString *)name;
- (void)resume;
- (void)invalidate;
@end
static TestListener *latestListener;
static BOOL failInitialization, failResume;
static int listenerCount;
@implementation TestListener
- (instancetype)initWithMachServiceName:(NSString *)name {
    if (failInitialization) return nil;
    if ((self = [super init])) { self.name = name; latestListener = self; listenerCount++; }
    return self;
}
- (void)resume {
    if (failResume) [NSException raise:@"ListenerFailure" format:@"resume failed"];
    self.resumed = YES;
}
- (void)invalidate { self.invalidated = YES; }
@end

// macOS SDK marks the iOS authorization value unavailable.
#define kCLAuthorizationStatusAuthorizedWhenInUse 4
#define NSXPCListener TestListener
#define NSXPCConnection TestConnection
#define NSXPCInterface TestInterface
#define NSXPCListenerDelegate TestListenerDelegate
#import "synchronous.m"
#undef NSXPCListener
#undef NSXPCConnection
#undef NSXPCInterface
#undef NSXPCListenerDelegate

static NSDictionary *state;
NSDictionary *runtime_location_source_state(void) { return state; }
static void check(BOOL value) { if (!value) abort(); }
static void query(RuntimeLocationSynchronous *helper, int enabled, int authorization) {
    __block int replies = 0;
    [helper getLocationServicesEnabledWithReplyBlock:^(NSError *error, int value) {
        check(!error && value == enabled); replies++;
    }];
    [helper getAuthorizationStatusForBundleID:@"example.one" orBundlePath:nil replyBlock:^(NSError *error, int value) {
        check(!error && value == authorization); replies++;
    }];
    [helper getAuthorizationStatusForBundleID:nil orBundlePath:@"/Applications/Example.app" replyBlock:^(NSError *error, int value) {
        check(!error && value == authorization); replies++;
    }];
    [helper getLocationForBundleID:nil orBundlePath:nil dynamicAccuracyReductionEnabled:NO
            allowsAlteredAccessoryLocations:NO replyBlock:^(NSError *error, NSData *fix) {
        BOOL allowed = enabled && authorization == 4 && [state[@"connected"] boolValue];
        check(!error && (allowed ? fix == recentRecord : !fix));
        replies++;
    }];
    check(replies == 4);
}
int main(void) {
    @autoreleasepool {
        Method enabled = class_getInstanceMethod(RuntimeLocationSynchronous.class,
                @selector(getLocationServicesEnabledWithReplyBlock:));
        Method authorization = class_getInstanceMethod(RuntimeLocationSynchronous.class,
                @selector(getAuthorizationStatusForBundleID:orBundlePath:replyBlock:));
        check(!strcmp(method_getTypeEncoding(enabled), "v24@0:8@?16"));
        check(!strcmp(method_getTypeEncoding(authorization), "v40@0:8@16@24@?32"));
        RuntimeLocationSynchronous *helper = [RuntimeLocationSynchronous new];
        state = @{@"enabled": @YES, @"authorization": @4, @"precise": @YES, @"connected": @YES};
        runtime_location_sync_update([NSMutableData dataWithLength:156], [NSDate date]);
        query(helper, 1, 4);
        runtime_location_sync_update(recentRecord, [NSDate dateWithTimeIntervalSinceNow:-121]);
        __block BOOL expired = NO;
        [helper getLocationForBundleID:nil orBundlePath:nil dynamicAccuracyReductionEnabled:NO
                allowsAlteredAccessoryLocations:NO replyBlock:^(NSError *error, NSData *record) {
            expired = !error && !record;
        }];
        check(expired);
        runtime_location_sync_update(recentRecord, [NSDate date]);
        state = @{@"enabled": @NO, @"authorization": @2, @"precise": @NO, @"connected": @YES};
        query(helper, 0, 2);
        state = @{@"connected": @NO};
        query(helper, 0, 0);
        state = @{@"enabled": @YES, @"authorization": @4, @"precise": @NO, @"connected": @NO};
        query(helper, 1, 4);
        check(runtime_location_sync_start() == 0);
        TestListener *first = latestListener;
        RuntimeLocationSynchronousDelegate *owner = synchronous_delegate;
        check(first.resumed && [first.name isEqual:@"com.apple.locationd.synchronous"]);
        check(runtime_location_sync_start() == 0 && listenerCount == 1);
        TestConnection *a = [TestConnection new], *b = [TestConnection new];
        check([owner listener:first shouldAcceptNewConnection:a]);
        check([owner listener:first shouldAcceptNewConnection:b]);
        check(a.resumed && b.resumed && owner.connections.count == 2 && a.exportedObject == b.exportedObject);
        [a invalidate];
        check(owner.connections.count == 1 && !b.invalidated);
        b.interruptionHandler();
        check(b.invalidated && owner.connections.count == 0);
        TestConnection *c = [TestConnection new], *d = [TestConnection new];
        check([owner listener:first shouldAcceptNewConnection:c] && [owner listener:first shouldAcceptNewConnection:d]);
        runtime_location_sync_stop(); runtime_location_sync_stop();
        check(first.invalidated && !first.delegate && owner.stopping && !owner.helper && owner.connections.count == 0);
        check(c.invalidated && d.invalidated && !c.exportedObject && !d.exportedInterface);
        check(!c.invalidationHandler && !d.interruptionHandler);
        check(![owner listener:first shouldAcceptNewConnection:[TestConnection new]]);
        check(runtime_location_sync_start() == 0 && latestListener != first && listenerCount == 2);
        runtime_location_sync_stop();
        failInitialization = YES;
        check(runtime_location_sync_start() == ENOMEM && !synchronous_listener && !synchronous_delegate);
        failInitialization = NO; failResume = YES;
        check(runtime_location_sync_start() == EIO && latestListener.invalidated && !latestListener.delegate);
        check(!synchronous_listener && !synchronous_delegate);
        failResume = NO;
        check(runtime_location_sync_start() == 0);
        runtime_location_sync_stop();
    }
    return 0;
}
