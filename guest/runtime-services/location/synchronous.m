// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>
#include <stdio.h>
#include "synchronous.h"
#include "source.h"

@protocol RuntimeLocationSynchronous <NSObject>
- (void)getLocationServicesEnabledWithReplyBlock:(void (^)(NSError *, int))reply;
- (void)getAuthorizationStatusForBundleID:(NSString *)bundleID orBundlePath:(NSString *)bundlePath
                             replyBlock:(void (^)(NSError *, int))reply;
- (void)getLocationForBundleID:(NSString *)bundleID orBundlePath:(NSString *)bundlePath
        dynamicAccuracyReductionEnabled:(BOOL)reduce allowsAlteredAccessoryLocations:(BOOL)altered
        replyBlock:(void (^)(NSError *, NSData *))reply;
@end

@interface RuntimeLocationSynchronous : NSObject <RuntimeLocationSynchronous>
@end
static NSData *recentRecord;
static NSDate *recentTimestamp;
void runtime_location_sync_update(NSData *record, NSDate *timestamp) {
    @synchronized(RuntimeLocationSynchronous.class) {
        recentRecord = record;
        recentTimestamp = timestamp;
    }
}

@implementation RuntimeLocationSynchronous
- (void)getLocationForBundleID:(NSString *)bundleID orBundlePath:(NSString *)bundlePath
        dynamicAccuracyReductionEnabled:(BOOL)reduce allowsAlteredAccessoryLocations:(BOOL)altered
        replyBlock:(void (^)(NSError *, NSData *))reply {
    NSDictionary *state = runtime_location_source_state();
    NSData *record = nil;
    if ([state[@"connected"] boolValue] && [state[@"enabled"] boolValue] &&
            [state[@"authorization"] intValue] == kCLAuthorizationStatusAuthorizedWhenInUse) {
        @synchronized(RuntimeLocationSynchronous.class) {
            if (recentTimestamp.timeIntervalSinceNow >= -120) record = recentRecord;
        }
    }
    reply(nil, record);
}
- (void)getLocationServicesEnabledWithReplyBlock:(void (^)(NSError *, int))reply {
    NSDictionary *state = runtime_location_source_state();
    int enabled = [state[@"enabled"] boolValue] ? 1 : 0;
    dprintf(2, "LocationSynchronous enabled=%d connected=%d\n", enabled, [state[@"connected"] boolValue]);
    reply(nil, enabled);
}
- (void)getAuthorizationStatusForBundleID:(NSString *)bundleID orBundlePath:(NSString *)bundlePath
                             replyBlock:(void (^)(NSError *, int))reply {
    (void)bundlePath;
    NSDictionary *state = runtime_location_source_state();
    int authorization = [state[@"authorization"] intValue];
    dprintf(2, "LocationSynchronous bundle=%s authorization=%d connected=%d\n",
            (bundleID ?: @"").UTF8String, authorization, [state[@"connected"] boolValue]);
    reply(nil, authorization);
}
@end

@interface RuntimeLocationSynchronousDelegate : NSObject <NSXPCListenerDelegate>
@property(nonatomic, strong) RuntimeLocationSynchronous *helper;
@property(nonatomic, strong) NSMutableSet<NSXPCConnection *> *connections;
@property(nonatomic) BOOL stopping;
- (void)stop;
@end
@implementation RuntimeLocationSynchronousDelegate
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    @synchronized(self) {
        if (self.stopping) return NO;
        connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeLocationSynchronous)];
        connection.exportedObject = self.helper;
        [self.connections addObject:connection];
        __weak RuntimeLocationSynchronousDelegate *owner = self;
        __weak NSXPCConnection *peer = connection;
        connection.invalidationHandler = ^{
            RuntimeLocationSynchronousDelegate *delegate = owner;
            NSXPCConnection *value = peer;
            @synchronized(delegate) { if (value) [delegate.connections removeObject:value]; }
        };
        connection.interruptionHandler = ^{ [peer invalidate]; };
        [connection resume];
        return YES;
    }
}
- (void)stop {
    NSArray<NSXPCConnection *> *connections;
    @synchronized(self) {
        self.stopping = YES;
        connections = self.connections.allObjects;
        [self.connections removeAllObjects];
        self.helper = nil;
    }
    for (NSXPCConnection *connection in connections) {
        connection.invalidationHandler = nil;
        connection.interruptionHandler = nil;
        [connection invalidate];
        connection.exportedObject = nil;
        connection.exportedInterface = nil;
    }
}
@end

static NSObject *synchronous_lock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSXPCListener *synchronous_listener;
static RuntimeLocationSynchronousDelegate *synchronous_delegate;

int runtime_location_sync_start(void) {
    @synchronized(synchronous_lock()) {
        if (synchronous_listener) return 0;
        RuntimeLocationSynchronousDelegate *delegate = [RuntimeLocationSynchronousDelegate new];
        delegate.helper = [RuntimeLocationSynchronous new];
        delegate.connections = [NSMutableSet new];
        NSXPCListener *listener = nil;
        @try {
            typedef id (*InitializeListener)(id __attribute__((ns_consumed)), SEL, id)
                __attribute__((ns_returns_retained));
            InitializeListener initialize = (InitializeListener)objc_msgSend;
            listener = initialize([NSXPCListener alloc], sel_registerName("initWithMachServiceName:"),
                                 @"com.apple.locationd.synchronous");
            if (!listener) return ENOMEM;
            listener.delegate = delegate;
            [listener resume];
        } @catch (NSException *error) {
            [delegate stop];
            [listener invalidate];
            listener.delegate = nil;
            dprintf(2, "LocationSynchronous start failed: %s\n", error.reason.UTF8String);
            return EIO;
        }
        synchronous_delegate = delegate;
        synchronous_listener = listener;
        return 0;
    }
}

void runtime_location_sync_stop(void) {
    @synchronized(synchronous_lock()) {
        if (!synchronous_listener) return;
        @synchronized(synchronous_delegate) { synchronous_delegate.stopping = YES; }
        [synchronous_listener invalidate];
        synchronous_listener.delegate = nil;
        [synchronous_delegate stop];
        synchronous_listener = nil;
        synchronous_delegate = nil;
        runtime_location_sync_update(nil, nil);
    }
}
