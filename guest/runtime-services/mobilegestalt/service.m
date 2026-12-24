// SPDX-License-Identifier: GPL-3.0-or-later
// Minimal MobileGestalt XPC helper for the runtime root.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import "service.h"
#include <errno.h>

@protocol MobileGestaltHelper <NSObject>
- (void)getServerAnswerForQuestion:(id)question reply:(void (^)(NSDictionary *reply))reply;
@end

static NSDictionary *answers(void) {
    static NSDictionary *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"main-screen-class": @24,
            @"main-screen-scale": @3,
            @"main-screen-width": @1170,
            @"main-screen-height": @2532,
            @"main-screen-orientation": @0,
            @"DeviceClassNumber": @1,
            @"ResearchFuse": @0,
            @"DeviceSupportsUSBTypeC": @YES,
            @"MainDisplayRotation": @0,
            @"DeviceMemorySize": @6442450944LL,
            @"SupportsForceTouch": @NO,
            @"PearlIDCapability": @YES,
        };
    });
    return table;
}

@interface MGHelper : NSObject <MobileGestaltHelper>
@end
@implementation MGHelper
- (void)getServerAnswerForQuestion:(id)question reply:(void (^)(NSDictionary *))reply {
    id answer = nil;
    if ([question isKindOfClass:NSString.class])
        answer = answers()[question];
    dprintf(2, "MobileGestaltHelper question=%s class=%s answer=%s\n",
            [[question description] UTF8String], object_getClassName(question),
            answer ? [[answer description] UTF8String] : "(none)");
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (answer) result[@"answer"] = answer;
    reply(result);
}
@end

@interface MGListenerDelegate : NSObject <NSXPCListenerDelegate>
@property(nonatomic, strong) MGHelper *helper;
@property(nonatomic, strong) NSMutableSet<NSXPCConnection *> *connections;
@property(nonatomic) BOOL stopping;
- (void)stop;

@end
@implementation MGListenerDelegate
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    @synchronized(self) {
        if (self.stopping) return NO;
        connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MobileGestaltHelper)];
        connection.exportedObject = self.helper;
        [self.connections addObject:connection];
        __weak MGListenerDelegate *owner = self;
        __weak NSXPCConnection *peer = connection;
        connection.invalidationHandler = ^{
            MGListenerDelegate *delegate = owner;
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

static NSObject *lifecycleLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSXPCListener *activeListener;
static MGListenerDelegate *activeDelegate;

int runtime_gestalt_start(void) {
    @synchronized(lifecycleLock()) {
        if (activeListener) return 0;
        MGListenerDelegate *delegate = [MGListenerDelegate new];
        delegate.helper = [MGHelper new];
        delegate.connections = [NSMutableSet new];
        NSXPCListener *listener = nil;
        @try {
            typedef id (*InitializeListener)(id __attribute__((ns_consumed)), SEL, id)
                __attribute__((ns_returns_retained));
            InitializeListener initialize = (InitializeListener)objc_msgSend;
            listener = initialize([NSXPCListener alloc], sel_registerName("initWithMachServiceName:"),
                    @"com.apple.mobilegestalt.xpc");
            if (!listener) return ENOMEM;
            listener.delegate = delegate;
            [listener resume];
        } @catch (NSException *error) {
            [delegate stop];
            [listener invalidate];
            dprintf(2, "MobileGestaltHelper start failed: %s\n", error.reason.UTF8String);
            return EIO;
        }
        activeDelegate = delegate;
        activeListener = listener;
        return 0;
    }
}

void runtime_gestalt_stop(void) {
    @synchronized(lifecycleLock()) {
        if (!activeListener) return;
        // Reject pending accepts before withdrawing the published listener.
        @synchronized(activeDelegate) { activeDelegate.stopping = YES; }
        [activeListener invalidate];
        activeListener.delegate = nil;
        [activeDelegate stop];
        activeListener = nil;
        activeDelegate = nil;
    }
}
