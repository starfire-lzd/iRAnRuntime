// SPDX-License-Identifier: GPL-3.0-or-later
#import "remote-alert.h"
#import <dlfcn.h>
#import <objc/message.h>

@protocol RuntimeRemoteAlertPresenter
- (void)activateRemoteAlert:(NSString *)identifier configuration:(NSDictionary *)configuration
                     reply:(void (^)(BOOL shown, NSError *error))reply;
- (void)invalidateRemoteAlert:(NSString *)identifier;
@end

@protocol RuntimeRemoteAlertObserver
- (void)remoteAlertDidDismiss:(NSString *)identifier error:(NSError *)error;
@end

@interface NSObject (RuntimeRemoteAlertNative)
- (id)initWithSessionManager:(id)manager;
- (void)activate;
- (void)remoteTransientOverlaySessionDidActivate:(id)session;
- (void)remoteTransientOverlaySessionDidDeactivate:(id)session;
- (void)remoteTransientOverlaySession:(id)session didInvalidateWithReason:(NSInteger)reason error:(NSError *)error;
@end

static NSError *alertError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"dev.iosruntime.remote-alert" code:code
                          userInfo:@{NSLocalizedDescriptionKey: message}];
}

@interface RuntimeRemoteAlertSession : NSObject <RuntimeRemoteAlertObserver>
@property(nonatomic, copy) NSString *sessionID;
@property(nonatomic, strong) id definition;
@property(nonatomic, strong) id configurationContext;
@property(nonatomic, strong) NSDictionary *provider;
@property(nonatomic, strong) NSXPCConnection *connection;
@property(nonatomic, strong) NSHashTable *observers;
@property(nonatomic) BOOL activated;
@property(nonatomic) BOOL activating;
@property(nonatomic) BOOL invalidated;
@property(nonatomic, copy) void (^didInvalidate)(void);
- (void)finishWithError:(NSError *)error;
@end

@implementation RuntimeRemoteAlertSession
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _sessionID = NSUUID.UUID.UUIDString;
    _observers = [NSHashTable weakObjectsHashTable];
    return self;
}
- (BOOL)isActivated { return self.activated; }
- (void)addSessionObserver:(id)observer { [self.observers addObject:observer]; }
- (void)removeSessionObserver:(id)observer { [self.observers removeObject:observer]; }
- (void)prepareWithConfigurationContext:(id)context { self.configurationContext = context; }
- (void)activateWithContext:(id)context {
    if (self.invalidated || self.activated || self.activating) return;
    if (!self.provider) {
        [self finishWithError:alertError(1, @"No presenter registered for remote alert")];
        return;
    }
    self.activating = YES;
    NSLog(@"RemoteAlert activating id=%@ presenter=%@", self.sessionID, self.provider[@"MachService"]);
    typedef id (*InitializeConnection)(id __attribute__((ns_consumed)), SEL, id, NSUInteger)
        __attribute__((ns_returns_retained));
    NSXPCConnection *connection = ((InitializeConnection)objc_msgSend)([NSXPCConnection alloc],
        @selector(initWithMachServiceName:options:), self.provider[@"MachService"], 0);
    self.connection = connection;
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeRemoteAlertPresenter)];
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RuntimeRemoteAlertObserver)];
    connection.exportedObject = self;
    __weak RuntimeRemoteAlertSession *weakSelf = self;
    connection.interruptionHandler = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishWithError:alertError(2, @"Remote alert presenter interrupted")];
        });
    };
    connection.invalidationHandler = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishWithError:alertError(3, @"Remote alert presenter disconnected")];
        });
    };
    [connection resume];
    NSMutableDictionary *configuration = [@{
        @"serviceName": self.provider[@"ServiceName"],
        @"viewControllerClassName": self.provider[@"ViewControllerClassName"]
    } mutableCopy];
    id userInfo = [self.configurationContext valueForKey:@"userInfo"];
    if ([userInfo isKindOfClass:NSDictionary.class]) configuration[@"userInfo"] = userInfo;
    id<RuntimeRemoteAlertPresenter> presenter = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf finishWithError:error]; });
    }];
    [presenter activateRemoteAlert:self.sessionID configuration:configuration reply:^(BOOL shown, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            RuntimeRemoteAlertSession *session = weakSelf;
            if (!session || session.invalidated) return;
            if (!shown || error) {
                [session finishWithError:error ?: alertError(4, @"Remote alert was not shown")];
                return;
            }
            session.activating = NO;
            session.activated = YES;
            NSLog(@"RemoteAlert displayed id=%@", session.sessionID);
            for (id observer in session.observers.allObjects)
                [observer remoteTransientOverlaySessionDidActivate:session];
        });
    }];
}
- (void)remoteAlertDidDismiss:(NSString *)identifier error:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([identifier isEqualToString:self.sessionID]) [self finishWithError:error];
    });
}
- (void)invalidate { [self finishWithError:nil]; }
- (void)finishWithError:(NSError *)error {
    if (self.invalidated) return;
    self.invalidated = YES;
    NSLog(@"RemoteAlert invalidated id=%@ error=%@", self.sessionID, error);
    self.activating = NO;
    NSArray *observers = self.observers.allObjects;
    if (self.activated) {
        self.activated = NO;
        for (id observer in observers) [observer remoteTransientOverlaySessionDidDeactivate:self];
    }
    NSXPCConnection *connection = self.connection;
    self.connection = nil;
    connection.interruptionHandler = nil;
    connection.invalidationHandler = nil;
    if (connection) {
        [[connection remoteObjectProxy] invalidateRemoteAlert:self.sessionID];
        [connection invalidate];
    }
    // Native SBRemoteTransientOverlaySession uses reason 2 for explicit invalidation.
    for (id observer in observers)
        [observer remoteTransientOverlaySession:self didInvalidateWithReason:2 error:error];
    [self.observers removeAllObjects];
    if (self.didInvalidate) self.didInvalidate();
    self.didInvalidate = nil;
}
@end

@interface RuntimeRemoteAlertManager : NSObject
@property(nonatomic, strong) NSMutableDictionary *sessions;
@property(nonatomic, strong) NSArray *providers;
@property(nonatomic, strong) id server;
@end

@implementation RuntimeRemoteAlertManager
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _sessions = [NSMutableDictionary dictionary];
    NSDictionary *declaration = [NSDictionary dictionaryWithContentsOfFile:@"/usr/local/share/runtime/providers.plist"];
    _providers = declaration[@"RemoteAlertProviders"] ?: @[];
    return self;
}
- (id)createSessionWithDefinition:(id)definition {
    RuntimeRemoteAlertSession *session = [RuntimeRemoteAlertSession new];
    session.definition = definition;
    __weak RuntimeRemoteAlertManager *weakSelf = self;
    NSString *identifier = session.sessionID;
    session.didInvalidate = ^{ [weakSelf.sessions removeObjectForKey:identifier]; };
    NSString *service = [definition valueForKey:@"serviceName"];
    NSString *controller = [definition valueForKey:@"viewControllerClassName"];
    for (NSDictionary *provider in self.providers) {
        if ([provider[@"ServiceName"] isEqual:service] &&
            [provider[@"ViewControllerClassName"] isEqual:controller] &&
            [provider[@"MachService"] isKindOfClass:NSString.class] && [provider[@"MachService"] length]) {
            session.provider = provider;
            break;
        }
    }
    self.sessions[session.sessionID] = session;
    NSLog(@"RemoteAlert created service=%@ controller=%@ registered=%d", service, controller, session.provider != nil);
    return session;
}
- (id)existingSessionWithSessionID:(NSString *)identifier options:(NSInteger)options {
    RuntimeRemoteAlertSession *session = self.sessions[identifier];
    return session.invalidated ? nil : session;
}
- (NSArray *)existingSessionsWithDefinition:(id)definition options:(NSInteger)options {
    NSMutableArray *matches = [NSMutableArray array];
    for (RuntimeRemoteAlertSession *session in self.sessions.allValues)
        if (!session.invalidated && [session.definition isEqual:definition]) [matches addObject:session];
    return matches;
}
@end

id runtime_remote_alert_start(void) {
    if (!dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW | RTLD_GLOBAL) ||
        !dlopen("/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard", RTLD_NOW | RTLD_GLOBAL)) {
        NSLog(@"RemoteAlert framework load failed: %s", dlerror());
        return nil;
    }
    Class serverClass = NSClassFromString(@"SBRemoteAlertHandleServer");
    if (!serverClass) return nil;
    RuntimeRemoteAlertManager *manager = [RuntimeRemoteAlertManager new];
    manager.server = [[serverClass alloc] initWithSessionManager:manager];
    if (!manager.server) return nil;
    [manager.server activate];
    NSLog(@"RemoteAlert native server active");
    return manager;
}
