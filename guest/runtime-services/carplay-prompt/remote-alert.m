// SPDX-License-Identifier: GPL-3.0-or-later
#import "remote-alert.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>

@class RuntimeAlertPeer;
@interface RuntimeAlertListener : NSObject <NSXPCListenerDelegate>
@property(nonatomic, strong) NSMutableSet<NSXPCConnection *> *connections;
@property(nonatomic, strong) RuntimeAlertPeer *activePeer;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) void (^reply)(BOOL, NSError *);
@property(nonatomic, copy) BOOL (^available)(void);
@property(nonatomic, copy) void (^present)(uint32_t);
@property(nonatomic, copy) void (^dismiss)(uint32_t);
@property(nonatomic) uint32_t token;
@property(nonatomic) BOOL ready;
@property(nonatomic) BOOL shown;
@property(nonatomic) BOOL stopping;
- (void)finish:(NSError *)error;
- (void)completeIfShown;
@end

@interface RuntimeAlertPeer : NSObject <RuntimeRemoteAlertPresenter>
@property(nonatomic, weak) RuntimeAlertListener *owner;
@property(nonatomic, weak) NSXPCConnection *connection;
@end

static dispatch_queue_t alertQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("dev.iosruntime.remote-alert-presenter", DISPATCH_QUEUE_SERIAL); });
    return queue;
}
static NSXPCListener *activeListener;
static RuntimeAlertListener *activeDelegate;
static uint32_t nextToken;
static NSError *alertError(int code) {
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
}

@implementation RuntimeAlertPeer
- (void)activateRemoteAlert:(NSString *)identifier configuration:(NSDictionary *)configuration reply:(void (^)(BOOL, NSError *))reply {
    (void)configuration;
    dispatch_async(alertQueue(), ^{
        RuntimeAlertListener *owner = self.owner;
        if (!owner || owner.stopping || !owner.available()) {
            reply(NO, alertError(ENOTCONN));
            return;
        }
        if (owner.activePeer) {
            if (owner.activePeer == self && [owner.identifier isEqualToString:identifier]) {
                if (owner.reply) reply(NO, alertError(EALREADY));
                else reply(YES, nil);
            } else reply(NO, alertError(EBUSY));
            return;
        }
        owner.activePeer = self;
        owner.identifier = identifier;
        owner.reply = reply;
        owner.shown = NO;
        owner.ready = NO;
        if (++nextToken == 0) ++nextToken;
        owner.token = nextToken;
        uint32_t token = owner.token;
        owner.present(token);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), alertQueue(), ^{
            if (owner.token == token && owner.reply) [owner finish:alertError(ETIMEDOUT)];
        });
    });
}
- (void)invalidateRemoteAlert:(NSString *)identifier {
    dispatch_async(alertQueue(), ^{
        RuntimeAlertListener *owner = self.owner;
        if (owner.activePeer == self && [owner.identifier isEqualToString:identifier])
            [owner finish:alertError(ECANCELED)];
    });
}
@end

@implementation RuntimeAlertListener
- (void)completeIfShown {
    if (self.activePeer && self.ready && self.shown && self.reply) {
        void (^reply)(BOOL, NSError *) = self.reply;
        self.reply = nil;
        reply(YES, nil);
    }
}
- (void)finish:(NSError *)error {
    if (!self.activePeer) return;
    RuntimeAlertPeer *peer = self.activePeer;
    NSString *identifier = self.identifier;
    uint32_t token = self.token;
    void (^reply)(BOOL, NSError *) = self.reply;
    self.activePeer = nil;
    self.identifier = nil;
    self.reply = nil;
    self.token = 0;
    self.shown = NO;
    self.ready = NO;
    if (reply) reply(NO, error ?: alertError(ECANCELED));
    id<RuntimeRemoteAlertObserver> observer = [peer.connection remoteObjectProxyWithErrorHandler:^(NSError *failure) { (void)failure; }];
    [observer remoteAlertDidDismiss:identifier error:error];
    self.dismiss(token);
}
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    __block BOOL accepted = NO;
    dispatch_sync(alertQueue(), ^{
        if (self.stopping) return;
        RuntimeAlertPeer *peer = [RuntimeAlertPeer new];
        peer.owner = self;
        peer.connection = connection;
        connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeRemoteAlertPresenter)];
        connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeRemoteAlertObserver)];
        connection.exportedObject = peer;
        [self.connections addObject:connection];
        __weak RuntimeAlertListener *owner = self;
        __weak NSXPCConnection *remote = connection;
        connection.invalidationHandler = ^{
            dispatch_async(alertQueue(), ^{
                RuntimeAlertListener *value = owner;
                NSXPCConnection *closed = remote;
                if (value.activePeer.connection == closed) [value finish:alertError(ECONNRESET)];
                if (closed) [value.connections removeObject:closed];
            });
        };
        connection.interruptionHandler = ^{ [remote invalidate]; };
        [connection resume];
        accepted = YES;
    });
    return accepted;
}
@end

int runtime_prompt_alert_start(BOOL (^available)(void), void (^present)(uint32_t), void (^dismiss)(uint32_t)) {
    __block int result = 0;
    dispatch_sync(alertQueue(), ^{
        if (activeListener) return;
        RuntimeAlertListener *delegate = [RuntimeAlertListener new];
        delegate.connections = [NSMutableSet new];
        delegate.available = available;
        delegate.present = present;
        delegate.dismiss = dismiss;
        NSXPCListener *listener = nil;
        @try {
            typedef id (*InitializeListener)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
            listener = ((InitializeListener)objc_msgSend)([NSXPCListener alloc], sel_registerName("initWithMachServiceName:"), @"dev.iosruntime.remote-alert-presenter");
            if (!listener) { result = ENOMEM; return; }
            listener.delegate = delegate;
            [listener resume];
            activeDelegate = delegate;
            activeListener = listener;
        } @catch (NSException *exception) {
            (void)exception;
            [listener invalidate];
            result = EIO;
        }
    });
    return result;
}

void runtime_prompt_alert_stop(void) {
    dispatch_sync(alertQueue(), ^{
        RuntimeAlertListener *delegate = activeDelegate;
        delegate.stopping = YES;
        [activeListener invalidate];
        activeListener.delegate = nil;
        [delegate finish:alertError(ECANCELED)];
        for (NSXPCConnection *connection in delegate.connections) {
            connection.invalidationHandler = nil;
            connection.interruptionHandler = nil;
            [connection invalidate];
            connection.exportedObject = nil;
        }
        [delegate.connections removeAllObjects];
        activeListener = nil;
        activeDelegate = nil;
    });
}
void runtime_prompt_alert_ready(BOOL accepted, NSError *error) {
    dispatch_async(alertQueue(), ^{
        activeDelegate.ready = accepted;
        if (!accepted) [activeDelegate finish:error ?: alertError(EIO)];
        else [activeDelegate completeIfShown];
    });
}
void runtime_prompt_alert_shown(uint32_t token, BOOL shown) {
    dispatch_async(alertQueue(), ^{
        if (!activeDelegate.activePeer || activeDelegate.token != token) return;
        if (!shown) [activeDelegate finish:alertError(EIO)];
        else { activeDelegate.shown = YES; [activeDelegate completeIfShown]; }
    });
}
void runtime_prompt_alert_dismissed(uint32_t token, NSError *error) {
    dispatch_async(alertQueue(), ^{
        if (activeDelegate.activePeer && activeDelegate.token == token) [activeDelegate finish:error];
    });
}
void runtime_prompt_alert_disconnect(void) {
    dispatch_async(alertQueue(), ^{
        activeDelegate.ready = NO;
        [activeDelegate finish:alertError(ENOTCONN)];
    });
}
