// SPDX-License-Identifier: GPL-3.0-or-later
#import "sharing.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>
#include <dlfcn.h>

@class SFDeviceDiscovery;

@protocol RuntimeSharingRequests <NSObject>
- (void)startProxCardTransactionWithOptions:(NSUInteger)options completion:(void (^)(BOOL))completion;
- (void)deviceDiscoveryActivate:(SFDeviceDiscovery *)request completion:(void (^)(NSError *))completion;
- (void)deviceDiscoveryUpdate:(SFDeviceDiscovery *)request;
@end

static NSXPCInterface *sharingInterface(void) {
    NSXPCInterface *interface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeSharingRequests)];
    Class discovery = NSClassFromString(@"SFDeviceDiscovery");
    if (discovery) {
        NSSet *classes = [NSSet setWithObject:discovery];
        [interface setClasses:classes forSelector:@selector(deviceDiscoveryActivate:completion:) argumentIndex:0 ofReply:NO];
        [interface setClasses:classes forSelector:@selector(deviceDiscoveryUpdate:) argumentIndex:0 ofReply:NO];
    }
    return interface;
}

static dispatch_queue_t sharingQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("runtime.sharing", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

@class SharingClient;
@interface SharingDelegate : NSObject <NSXPCListenerDelegate>
@property(nonatomic, copy) BOOL (^available)(void);
@property(nonatomic, strong) NSMutableSet<NSXPCConnection *> *connections;
@property(nonatomic, weak) SharingClient *reservation;
@property(nonatomic) BOOL stopping;
@end

@interface SharingClient : NSObject <RuntimeSharingRequests>
@property(nonatomic, weak) SharingDelegate *owner;
@property(nonatomic, weak) NSXPCConnection *connection;
@end

@implementation SharingClient
- (void)deviceDiscoveryActivate:(SFDeviceDiscovery *)request completion:(void (^)(NSError *))completion {
    (void)request;
    completion([NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP
                              userInfo:@{NSLocalizedDescriptionKey: @"Device discovery is unavailable"}]);
}
- (void)deviceDiscoveryUpdate:(SFDeviceDiscovery *)request { (void)request; }
- (void)startProxCardTransactionWithOptions:(NSUInteger)options completion:(void (^)(BOOL))completion {
    dispatch_async(sharingQueue(), ^{
        SharingDelegate *owner = self.owner;
        BOOL accepted = owner && !owner.stopping && self.connection &&
            [owner.connections containsObject:self.connection] && owner.available && owner.available() &&
            (!owner.reservation || owner.reservation == self);
        if (accepted) owner.reservation = self;
        NSLog(@"SharingServices prox transaction options=%lu accepted=%d", (unsigned long)options, accepted);
        completion(accepted);
    });
}
@end

@implementation SharingDelegate
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    dispatch_async(sharingQueue(), ^{
        if (self.stopping) { [connection invalidate]; return; }
        SharingClient *client = [SharingClient new];
        client.owner = self;
        client.connection = connection;
        connection.exportedInterface = sharingInterface();
        connection.exportedObject = client;
        [self.connections addObject:connection];
        __weak SharingDelegate *owner = self;
        __weak NSXPCConnection *peer = connection;
        __weak SharingClient *endpoint = client;
        void (^release)(void) = ^{
            dispatch_async(sharingQueue(), ^{
                SharingDelegate *delegate = owner;
                NSXPCConnection *value = peer;
                if (delegate.reservation == endpoint) delegate.reservation = nil;
                if (value) {
                    [delegate.connections removeObject:value];
                    value.invalidationHandler = nil;
                    value.interruptionHandler = nil;
                    [value invalidate];
                    value.exportedObject = nil;
                    value.exportedInterface = nil;
                }
            });
        };
        connection.invalidationHandler = release;
        connection.interruptionHandler = release;
        [connection resume];
    });
    return YES;
}
@end

static NSXPCListener *activeListener;
static SharingDelegate *activeDelegate;

int runtime_sharing_start(BOOL (^available)(void)) {
    if (!dlopen("/System/Library/PrivateFrameworks/Sharing.framework/Sharing", RTLD_NOW | RTLD_GLOBAL))
        return ENOENT;
    __block int result = 0;
    dispatch_sync(sharingQueue(), ^{
        if (activeListener) return;
        SharingDelegate *delegate = [SharingDelegate new];
        delegate.available = available;
        delegate.connections = [NSMutableSet new];
        NSXPCListener *listener = nil;
        @try {
            typedef id (*InitializeListener)(id __attribute__((ns_consumed)), SEL, id)
                __attribute__((ns_returns_retained));
            listener = ((InitializeListener)objc_msgSend)([NSXPCListener alloc],
                sel_registerName("initWithMachServiceName:"), @"com.apple.SharingServices");
            if (!listener) { result = ENOMEM; return; }
            listener.delegate = delegate;
            [listener resume];
            activeDelegate = delegate;
            activeListener = listener;
        } @catch (NSException *error) {
            delegate.stopping = YES;
            [listener invalidate];
            result = EIO;
            NSLog(@"SharingServices start failed: %@", error.reason);
        }
    });
    return result;
}

void runtime_sharing_reset(void) {
    dispatch_async(sharingQueue(), ^{ activeDelegate.reservation = nil; });
}

void runtime_sharing_stop(void) {
    dispatch_sync(sharingQueue(), ^{
        SharingDelegate *delegate = activeDelegate;
        delegate.stopping = YES;
        [activeListener invalidate];
        activeListener.delegate = nil;
        delegate.reservation = nil;
        for (NSXPCConnection *connection in delegate.connections) {
            connection.invalidationHandler = nil;
            connection.interruptionHandler = nil;
            [connection invalidate];
            connection.exportedObject = nil;
            connection.exportedInterface = nil;
        }
        [delegate.connections removeAllObjects];
        delegate.available = nil;
        activeListener = nil;
        activeDelegate = nil;
    });
}
