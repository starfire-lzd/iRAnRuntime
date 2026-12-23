// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <UIKit/UIGeometry.h>
#import "../runtime-manager/running-board.h"
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <stdarg.h>
#import <unistd.h>
#import <mach/mach.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#import <xpc/xpc.h>

extern kern_return_t bootstrap_look_up(mach_port_t, const char *, mach_port_t *);

static const char *const serviceName = "dev.iosruntime.scene-host";
static const char *const shellService = "com.apple.frontboard.systemappservices";
static BOOL gDismissBootUI = NO;
static id gDisplayConfiguration;
static id gDisplayContext;

static NSString *IOSIdentityBundle(id identity, NSString *workspace) {
    if (!identity || !workspace.length) return nil;
    for (NSString *key in @[@"embeddedApplicationIdentifier", @"bundleIdentifier", @"applicationIdentifier"]) {
        @try {
            id value = [identity valueForKey:key];
            if ([value isKindOfClass:NSString.class] && [value isEqualToString:workspace])
                return value;
        } @catch (__unused NSException *e) {}
    }
    NSString *description = [identity respondsToSelector:@selector(description)] ? [identity description] : nil;
    if ([description isKindOfClass:NSString.class] && [description rangeOfString:workspace].location != NSNotFound)
        return workspace;
    return nil;
}

static void sceneLog(const char *format, ...) {
    int fd = open("/private/var/tmp/runtime-scene-host.log",
                  O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0)
        return;
    va_list arguments;
    va_start(arguments, format);
    vdprintf(fd, format, arguments);
    va_end(arguments);
    close(fd);
}

static void recordRecentApplication(NSString *bundle) {
    if (!bundle.length || [bundle isEqualToString:@"com.apple.CarPlayApp"]) return;
    NSString *path = @"/private/var/tmp/runtime-recent-apps";
    NSArray<NSString *> *existing = [NSArray arrayWithContentsOfFile:path];
    if (![existing isKindOfClass:NSArray.class]) existing = @[];
    NSMutableArray<NSString *> *updated = [NSMutableArray arrayWithObject:bundle];
    for (NSString *entry in existing)
        if ([entry isKindOfClass:NSString.class] && entry.length && ![entry isEqualToString:bundle] &&
            updated.count < 3)
            [updated addObject:entry];
    [updated writeToFile:path atomically:YES];
    sceneLog("RuntimeSceneHost recent-apps updated=%s\n", [updated componentsJoinedByString:@","].UTF8String);
}

static int dismissInterstitialOverlayForExperiment(void) {
    void *framework = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW);
    if (!framework) {
        sceneLog("RuntimeSceneHost boot-ui dismiss dlopen failed: %s\n", dlerror());
        return -1;
    }
    void (*dismissFn)(id) = (void (*)(id))dlsym(framework, "BKSDisplayServicesDismissInterstitialRenderOverlay");
    if (!dismissFn) {
        sceneLog("RuntimeSceneHost boot-ui dismiss symbol missing: %s\n", dlerror());
        return -1;
    }
    sceneLog("RuntimeSceneHost boot-ui dismiss calling BKSDisplayServicesDismissInterstitialRenderOverlay(nil)\n");
    dismissFn(nil);
    sceneLog("RuntimeSceneHost boot-ui dismiss returned\n");
    return 0;
}

@protocol SceneScreen <NSObject>
+ (instancetype)mainScreen;
- (CGFloat)scale;
@end

@protocol SceneDisplay <NSObject>
+ (instancetype)mainDisplay;
@property(nonatomic, readonly) uint32_t displayId;
@property(nonatomic, readonly) CGRect bounds;
@property(nonatomic, readonly) NSUInteger pointScale;
@property(nonatomic, readonly) CGFloat maximumLogicalScale;
@property(nonatomic, readonly) CGFloat minimumLogicalScale;
@property(nonatomic, readonly) CGSize nativeSize;
@property(nonatomic, readonly) CGSize logicalScale;
@property(nonatomic, readonly) NSString *name;
@end

@protocol SceneDisplayConfiguration <NSObject>
- (CGFloat)pointScale;
@end

@protocol SceneContext <NSObject>
+ (instancetype)remoteContextWithOptions:(NSDictionary *)options;
@property(nonatomic, strong) CALayer *layer;
@property(nonatomic, readonly) uint32_t contextId;
@property(nonatomic, readonly) uint32_t displayId;
@property(nonatomic, readonly) uint32_t commitId;
@property(nonatomic) float level;
- (BOOL)valid;
- (BOOL)waitForCommitId:(uint32_t)commit timeout:(double)seconds;
- (BOOL)waitForRenderingWithTimeout:(double)seconds;
- (void)invalidate;
@end

@protocol SceneWorkspaceDomain <NSObject>
+ (id)startWorkspaceDomainListener;
@end

@protocol SceneWorkspaceOptions <NSObject>
+ (instancetype)optionsWithDelegate:(id)delegate;
@property(nonatomic, getter=isDefaultShellEndpointEnabled) BOOL defaultShellEndpointEnabled;
@property(nonatomic, getter=isEndpointMonitoringEnabled) BOOL endpointMonitoringEnabled;
@end

@protocol SceneWorkspaceEndpoint <NSObject>
@property(nonatomic, readonly) BOOL isNullEndpoint;
- (void)encodeWithXPCDictionary:(xpc_object_t)dictionary;
@end

@protocol SceneProcessManager <NSObject>
- (id)processForPID:(pid_t)pid;
+ (instancetype)sharedInstance;
@property(nonatomic, readonly) id<SceneWorkspaceEndpoint> incomingWorkspaceEndpoint;
- (void)addObserver:(id)observer;
@end

@protocol SceneNamedWorkspace <NSObject>
+ (instancetype)workspaceWithIdentifier:(NSString *)identifier;
@property(nonatomic, readonly) NSString *workspaceIdentifier;
@property(nonatomic, weak) id delegate;
- (id)createSceneWithDefinition:(id)definition;
@end

@interface NSObject (SceneDisplayInsets)
- (UIEdgeInsets)peripheryInsets;
- (UIEdgeInsets)safeAreaInsetsPortrait;
- (UIEdgeInsets)safeAreaInsetsLandscapeLeft;
- (UIEdgeInsets)safeAreaInsetsLandscapeRight;
- (UIEdgeInsets)safeAreaInsetsPortraitUpsideDown;
- (CGFloat)homeAffordanceOverlayAllowance;
- (CGFloat)systemMinimumMargin;
- (void)setPeripheryInsets:(UIEdgeInsets)insets;
- (void)setSafeAreaInsetsPortrait:(UIEdgeInsets)insets;
- (void)setSafeAreaInsetsLandscapeLeft:(UIEdgeInsets)insets;
- (void)setSafeAreaInsetsLandscapeRight:(UIEdgeInsets)insets;
- (void)setSafeAreaInsetsPortraitUpsideDown:(UIEdgeInsets)insets;
- (void)setHomeAffordanceOverlayAllowance:(CGFloat)value;
- (void)setSystemMinimumMargin:(CGFloat)value;
@end

@interface NSObject (SceneWorkspaceRequests)
+ (id)definition;
+ (id)identityForIdentifier:(NSString *)identifier workspaceIdentifier:(NSString *)workspace;
- (void)setIdentity:(id)identity;
- (void)setSpecification:(id)specification;
- (void)setClientIdentity:(id)identity;
- (id)specification;
- (id)settings;
- (id)clientSettings;
- (void)addObserver:(id)observer;
- (id)layerManager;
- (NSArray *)layers;
- (uint32_t)contextID;
- (BOOL)isKeyboardLayer;
- (BOOL)isKeyboardProxyLayer;
+ (id)sharedInstance;
- (void)start;
+ (id)defaultContext;
- (id)defaultContext;
- (void)setDefaultContext:(id)context;
+ (id)specification;
- (id)initWithCADisplay:(id)display;
- (void)configureParameters:(void (^)(id))block;
- (void)setDisplay:(id)display;
- (void)updateSettingsWithBlock:(void (^)(id))block;
- (void)setInterfaceOrientation:(NSInteger)orientation;
- (void)setForeground:(BOOL)foreground;
- (void)setOccluded:(BOOL)occluded;
+ (id)buildModeForReason:(NSString *)reason builder:(void (^)(id))builder;
- (void)setDigitizerEnabled:(BOOL)enabled;
- (void)setInitializeReadyForInteraction:(BOOL)value;
- (void)setInitializeDisplayManager:(BOOL)value;
- (void)setShouldWaitForMigrator:(BOOL)value;
- (void)setResetDarkBootState:(BOOL)value;
- (void)ui_setHitTestsAsOpaque:(BOOL)value;
- (void)setProximityDetectionMode:(int)mode;
- (id)requestUISensorMode:(id)mode;
- (void)activateWithTransitionContext:(id)context;
- (NSString *)internalWorkspaceIdentifier;
+ (id)identityForInjectedEndpointToProcessIdentity:(id)identity;
@end

@protocol SceneClientProcess <NSObject>
- (id)identity;
- (pid_t)pid;
@end

@interface CALayer (RuntimeSceneHostLayer)
@property(nonatomic) uint32_t contextId;
@property(nonatomic) BOOL hitTestsAsOpaque;
@end

@protocol FBProcessManagerObserver <NSObject>
- (void)processManager:(id)manager didAddProcess:(id<SceneClientProcess>)process;
- (void)processManager:(id)manager didRemoveProcess:(id<SceneClientProcess>)process;
@end

@protocol RuntimeLayoutPublishing <NSObject>
+ (id)configurationForContinuityDisplay;
+ (id)publisherWithConfiguration:(id)configuration;
- (void)activate;
- (void)flush;
- (id)currentLayout;
@end

@interface RuntimeSceneHost : NSObject <FBProcessManagerObserver>
@property(nonatomic, strong) id<SceneContext> context;
@property(nonatomic, strong) CALayer *root;
@property(nonatomic, strong) CALayer *hostLayer;
@property(nonatomic, strong) id systemShellService;
@property(nonatomic, strong) id<RuntimeLayoutPublishing> continuityPublisher;
@property(nonatomic, strong) id sensorMode;
@property(nonatomic) pid_t owner;
@property(nonatomic) pid_t desktopPID;
@property(nonatomic) RBRecord foregroundApp;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, strong) id<SceneWorkspaceEndpoint> workspaceEndpoint;
@property(nonatomic, strong) id<SceneNamedWorkspace> sceneWorkspace;
@property(nonatomic) uint32_t lastCommit;
@property(nonatomic, strong) id foregroundScene;
@property(nonatomic) BOOL usesDefaultShell;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id<SceneNamedWorkspace>> *workspaces;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *scenesByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, CALayer *> *layersByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *dashboardScenesByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *clusterScenesByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, CALayer *> *dashboardLayersByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, CALayer *> *clusterLayersByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *bundleByPID;
@end

static void activateForegroundScene(RuntimeSceneHost *host, pid_t pid, NSString *identifier);
static void resolveLaunchedApp(RuntimeSceneHost *host, NSString *bundle, int attempt);

static NSString *contextOption(const char *symbol) {
    NSString *const __unsafe_unretained *value =
        (NSString *const __unsafe_unretained *)dlsym(RTLD_DEFAULT, symbol);
    return value ? *value : nil;
}

static id<SceneDisplay> nativeDisplay(void) {
    Class<SceneDisplay> cls = (Class<SceneDisplay>)NSClassFromString(@"CADisplay");
    return [cls respondsToSelector:@selector(mainDisplay)] ? [cls mainDisplay] : nil;
}

static id<SceneNamedWorkspace> workspaceForBundle(RuntimeSceneHost *host, NSString *bundle) {
    if (!bundle.length) return nil;
    id<SceneNamedWorkspace> workspace = host.workspaces[bundle];
    if (!workspace) {
        Class<SceneNamedWorkspace> cls = (Class<SceneNamedWorkspace>)NSClassFromString(@"FBSceneWorkspace");
        if (![cls respondsToSelector:@selector(workspaceWithIdentifier:)]) return nil;
        workspace = [cls workspaceWithIdentifier:bundle];
        if (workspace) {
            workspace.delegate = host;
            host.workspaces[bundle] = workspace;
            sceneLog("RuntimeSceneHost native secondary workspace requested=%s actual=%s\n",
                     bundle.UTF8String, workspace.workspaceIdentifier.UTF8String ?: "(none)");
        }
    }
    return workspace;
}

static void showLayerForPID(RuntimeSceneHost *host, pid_t pid) {
    if (host.desktopPID <= 0) {
        for (NSNumber *key in host.bundleByPID)
            if ([host.bundleByPID[key] isEqualToString:@"com.apple.CarPlayApp"]) {
                host.desktopPID = key.intValue;
                break;
            }
    }
    BOOL desktopForeground = pid == host.desktopPID ||
        [host.bundleByPID[@(pid)] isEqualToString:@"com.apple.CarPlayApp"];
    for (NSNumber *key in host.layersByPID) {
        CALayer *layer = host.layersByPID[key];
        layer.hidden = YES;
        layer.mask = nil;
    }
    CALayer *foregroundLayer = host.layersByPID[@(pid)];
    if (desktopForeground) {
        if (foregroundLayer) {
            foregroundLayer.hidden = NO;
            [host.root addSublayer:foregroundLayer];
        }
        host.hostLayer = foregroundLayer;
    } else {
        if (foregroundLayer) {
            foregroundLayer.hidden = NO;
            [host.root addSublayer:foregroundLayer];
        }
        CALayer *desktopLayer = host.layersByPID[@(host.desktopPID)];
        if (desktopLayer && host.desktopPID != pid) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            CAShapeLayer *mask = [CAShapeLayer layer];
            mask.frame = desktopLayer.bounds;
            CGPathRef path = CGPathCreateWithRect(CGRectMake(0, 0, 64, desktopLayer.bounds.size.height), NULL);
            mask.path = path;
            CGPathRelease(path);
            desktopLayer.mask = mask;
            desktopLayer.hidden = NO;
            [host.root addSublayer:desktopLayer];
            [CATransaction commit];
        }
        host.hostLayer = foregroundLayer;
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:@"/private/var/tmp/runtime-show-cluster"]) {
        for (NSNumber *key in host.layersByPID)
            host.layersByPID[key].hidden = YES;
        CALayer *clusterLayer = host.clusterLayersByPID[@(pid)];
        if (clusterLayer) {
            clusterLayer.hidden = NO;
            [host.root addSublayer:clusterLayer];
            host.hostLayer = clusterLayer;
        }
    } else if ([[NSFileManager defaultManager] fileExistsAtPath:@"/private/var/tmp/runtime-show-dashboard"]) {
        for (NSNumber *key in host.layersByPID)
            host.layersByPID[key].hidden = YES;
        CALayer *dashboardLayer = host.dashboardLayersByPID[@(pid)];
        if (dashboardLayer) {
            dashboardLayer.hidden = NO;
            [host.root addSublayer:dashboardLayer];
            host.hostLayer = dashboardLayer;
        }
    }
    NSString *bundle = host.bundleByPID[@(pid)] ?: @"";
    [bundle writeToFile:@"/private/var/tmp/runtime-foreground-bundle" atomically:YES
               encoding:NSUTF8StringEncoding error:nil];
    host.foregroundScene = host.scenesByPID[@(pid)];
    sceneLog("RuntimeSceneHost switched foreground layer pid=%d layer=%d scene=%s\n",
             pid, host.hostLayer != nil, host.foregroundScene ? object_getClassName(host.foregroundScene) : "(nil)");
}

@implementation RuntimeSceneHost
- (void)processManager:(id)manager didAddProcess:(id<SceneClientProcess>)process {
    pid_t pid = process.pid;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.usesDefaultShell && pid == self.owner) {
            sceneLog("RuntimeSceneHost native foreground process registered pid=%d\n", pid);
            activateForegroundScene(self, pid, self.bundleIdentifier);
        }
    });
}

- (void)processManager:(id)manager didRemoveProcess:(id<SceneClientProcess>)process {
    pid_t pid = process.pid;
    dispatch_async(dispatch_get_main_queue(), ^{ [self releaseWindowForPID:pid]; });
}

- (void)workspace:(id<SceneNamedWorkspace>)workspace didReceiveSceneRequestWithOptions:(id)options
       fromProcess:(id<SceneClientProcess>)process completion:(void (^)(id, NSError *))completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        pid_t caller = [process respondsToSelector:@selector(pid)] ? [process pid] : 0;
        sceneLog("RuntimeSceneHost native workspace delegate pid=%d workspace=%s main=%d\n",
                 caller, workspace.workspaceIdentifier.UTF8String, NSThread.isMainThread);
        int error = ENOTSUP;
        id scene = nil;
        NSString *callerBundle = caller > 0 ? self.bundleByPID[@(caller)] : nil;
        id callerIdentity = [process respondsToSelector:@selector(identity)] ? [process identity] : nil;
        if (!callerBundle && workspace && self.workspaces[workspace.workspaceIdentifier] == workspace)
            callerBundle = IOSIdentityBundle(callerIdentity, workspace.workspaceIdentifier);
        sceneLog("RuntimeSceneHost workspace caller pid=%d bundle=%s identity=%s\n", caller,
                 callerBundle.UTF8String ?: "(nil)",
                 [[callerIdentity description] UTF8String] ?: "(nil)");
        if (!NSThread.isMainThread || !workspace || self.workspaces[workspace.workspaceIdentifier] != workspace) {
            error = EINVAL;
        } else if (caller <= 0 || !callerBundle || ![callerBundle isEqualToString:workspace.workspaceIdentifier]) {
            error = EPERM;
        } else {
            id client = [process respondsToSelector:@selector(identity)] ? [process identity] : nil;
            id specification = [options respondsToSelector:@selector(specification)]
                ? [options specification] : nil;
            Class identityClass = NSClassFromString(@"FBSSceneIdentity");
            Class definitionClass = NSClassFromString(@"FBSSceneDefinition");
            if (client && specification &&
                [identityClass respondsToSelector:@selector(identityForIdentifier:workspaceIdentifier:)] &&
                [definitionClass respondsToSelector:@selector(definition)]) {
                id identity = [identityClass identityForIdentifier:[callerBundle stringByAppendingString:@".main"]
                                                workspaceIdentifier:workspace.workspaceIdentifier];
                id definition = [definitionClass definition];
                if (identity && [definition respondsToSelector:@selector(setIdentity:)] &&
                    [definition respondsToSelector:@selector(setSpecification:)] &&
                    [definition respondsToSelector:@selector(setClientIdentity:)]) {
                    [definition setIdentity:identity];
                    [definition setSpecification:specification];
                    [definition setClientIdentity:client];
                    scene = [workspace createSceneWithDefinition:definition];
                    error = scene ? 0 : EIO;
                }
            }
        }
        sceneLog("RuntimeSceneHost native workspace scene result=%d class=%s\n",
                 error, scene ? object_getClassName(scene) : "(nil)");
        if (completion)
            completion(scene, error ? [NSError errorWithDomain:NSPOSIXErrorDomain code:error userInfo:nil] : nil);
    });
}

- (void)requestForegroundForBundle:(NSString *)bundle peer:(pid_t)peer reply:(xpc_object_t)reply {
    int error = EINVAL;
    BOOL foreground = NO;
    id<SceneDisplay> display = nil;
    CGRect bounds = CGRectZero;
    uint32_t displayID = 0;
    if (peer > 0 && bundle.length) {
        {
            RBRecord app = {.role = RB_APP, .pid = peer};
            error = rb_call(RB_QUERY, &app, MACH_PORT_NULL);
            if (!error && app.pid != peer)
                error = EPERM;
            if (error) {
                sceneLog("RuntimeSceneHost foreground query pid=%d error=%d\n", peer, error);
                xpc_dictionary_set_int64(reply, "error", error);
                return;
            }
            display = nativeDisplay();
            if ([display respondsToSelector:@selector(bounds)])
                bounds = display.bounds;
            if (![display respondsToSelector:@selector(displayId)] ||
                CGRectIsEmpty(bounds) || CGRectIsInfinite(bounds)) {
                error = ENODEV;
            } else {
                error = rb_call(RB_ACQUIRE, &app, MACH_PORT_NULL);
                if (error) {
                    xpc_dictionary_set_int64(reply, "error", error);
                    return;
                }
                self.foregroundApp = app;
                xpc_dictionary_set_uint64(reply, "app-generation", app.generation);
                sceneLog("RuntimeSceneHost RuntimeBoard foreground pid=%d generation=%u state=%d\n",
                         app.pid, app.generation, app.state);
                self.owner = peer;
                self.bundleIdentifier = bundle;
                self.bundleByPID[@(peer)] = bundle;
                workspaceForBundle(self, bundle);
                foreground = YES;
                error = ENOTSUP;
                NSString *sceneIdentifier = [bundle stringByAppendingString:@".main"];
                displayID = display.displayId;
                xpc_dictionary_set_string(reply, "scene-id", sceneIdentifier.UTF8String);
                xpc_dictionary_set_uint64(reply, "display-id", displayID);
                xpc_dictionary_set_double(reply, "width", bounds.size.width);
                xpc_dictionary_set_double(reply, "height", bounds.size.height);
                if ([self.workspaceEndpoint respondsToSelector:@selector(encodeWithXPCDictionary:)] &&
                    !self.workspaceEndpoint.isNullEndpoint) {
                    xpc_object_t endpoint = xpc_dictionary_create(NULL, NULL, 0);
                    [self.workspaceEndpoint encodeWithXPCDictionary:endpoint];
                    if (xpc_dictionary_get_count(endpoint)) {
                        xpc_dictionary_set_value(reply, "workspace-endpoint", endpoint);
                        sceneLog("RuntimeSceneHost issued native workspace endpoint pid=%d\n", peer);
                    }
                }
            }
        }
    }
    xpc_dictionary_set_bool(reply, "foreground", foreground);
    xpc_dictionary_set_bool(reply, "accepted", false);
    xpc_dictionary_set_int64(reply, "error", error);
    sceneLog("RuntimeSceneHost foreground request pid=%d bundle=%s foreground=%d display=%u bounds=%.0fx%.0f native-activation=%d\n",
             peer, bundle.UTF8String ?: "(invalid)", foreground, displayID,
             bounds.size.width, bounds.size.height, error);
}

- (int)connectDisplayWithMarker:(BOOL)showMarker {
    mach_port_t server = MACH_PORT_NULL;
    kern_return_t result = bootstrap_look_up(bootstrap_port, "com.apple.CARenderServer", &server);
    sceneLog("RuntimeSceneHost native CA service lookup=%#x port=%#x\n", result, server);
    if (result != KERN_SUCCESS || !MACH_PORT_VALID(server))
        return ENOTCONN;

    Class<SceneContext> contextClass = (Class<SceneContext>)NSClassFromString(@"CAContext");
    id<SceneDisplay> display = nativeDisplay();
    NSString *portKey = contextOption("kCAContextPortNumber");
    NSString *displayKey = contextOption("kCAContextDisplayId");
    NSString *visibleKey = contextOption("kCAContextDisplayable");
    if (![display respondsToSelector:@selector(displayId)] ||
        ![display respondsToSelector:@selector(bounds)] ||
        ![contextClass respondsToSelector:@selector(remoteContextWithOptions:)] ||
        !portKey || !displayKey || !visibleKey) {
        sceneLog("RuntimeSceneHost native main display or context interface unavailable\n");
        mach_port_deallocate(mach_task_self(), server);
        return ENOTSUP;
    }

    CGRect bounds = display.bounds;
    CGFloat pointScale = 1.0;
    if ([display respondsToSelector:@selector(pointScale)]) {
        CGFloat reported = display.pointScale;
        if (reported > 0)
            pointScale = reported;
    }
    sceneLog("RuntimeSceneHost native display name=%s id=%u bounds=%.0fx%.0f pointScale=%.2f\n",
            [display.name UTF8String] ?: "(unknown)", display.displayId,
            bounds.size.width, bounds.size.height, pointScale);
    if ([display respondsToSelector:@selector(maximumLogicalScale)]) {
        sceneLog("RuntimeSceneHost display maximumLogicalScale=%.2f minimumLogicalScale=%.2f\n",
                display.maximumLogicalScale, display.minimumLogicalScale);
    }
    if ([display respondsToSelector:@selector(nativeSize)]) {
        CGSize nativeSize = display.nativeSize;
        sceneLog("RuntimeSceneHost display nativeSize=%.0fx%.0f\n", nativeSize.width, nativeSize.height);
    }
    if ([display respondsToSelector:@selector(logicalScale)]) {
        CGSize logicalScale = display.logicalScale;
        sceneLog("RuntimeSceneHost display logicalScale=%.2fx%.2f\n", logicalScale.width, logicalScale.height);
    }
    if (CGRectIsEmpty(bounds) || CGRectIsInfinite(bounds)) {
        mach_port_deallocate(mach_task_self(), server);
        return ENODEV;
    }

    NSString *nameKey = contextOption("kCAContextDisplayName");
    NSString *boundsKey = contextOption("kCAContextDefinesDisplayBounds");
    id<SceneContext> context = nil;
    BOOL bound = NO;
    for (int attempt = 0; attempt < 24; attempt++) {
        NSMutableDictionary *options = [NSMutableDictionary dictionaryWithDictionary:@{
            portKey: @(server), displayKey: @(display.displayId), visibleKey: @YES
        }];
        if (nameKey)
            options[nameKey] = @"RuntimeSceneHost";
        if (boundsKey)
            options[boundsKey] = @YES;
        context = [contextClass remoteContextWithOptions:options];
        sceneLog("RuntimeSceneHost native parent context=%u requested-display=%u returned-display=%u "
                 "valid=%d attempt=%d\n",
                 context.contextId, display.displayId, context.displayId,
                 [context valid], attempt);
        if (!context.contextId || ![context valid] || context.displayId != display.displayId) {
            [context invalidate];
            context = nil;
            NSDate *retry = [NSDate dateWithTimeIntervalSinceNow:0.25];
            [[NSRunLoop currentRunLoop] runUntilDate:retry];
            continue;
        }
        bound = YES;
        break;
    }
    mach_port_deallocate(mach_task_self(), server);
    self.context = context;
    if (!self.context)
        return EIO;
    self.root = [CALayer layer];
    self.root.contentsScale = pointScale;
    self.root.frame = (CGRect){CGPointZero,
        {bounds.size.width / pointScale, bounds.size.height / pointScale}};
    if (!bound)
        return EXDEV;
    self.context.level = 4000.0f;
    sceneLog("RuntimeSceneHost parent context level=%.1f valid=%d display=%u\n",
             self.context.level, [self.context valid], self.context.displayId);
    if (showMarker) {
        static const unsigned char frames[8][3] = {
            {220, 50, 47}, {37, 171, 80}, {40, 109, 224}, {220, 50, 47},
            {37, 171, 80}, {40, 109, 224}, {220, 50, 47}, {37, 171, 80}
        };
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.context.layer = self.root;
        [CATransaction commit];
        [CATransaction flush];
        BOOL anyAcknowledged = NO;
        uint32_t previous = 0;
        for (int frame = 0; frame < 8; frame++) {
            CGColorRef color = CGColorCreateSRGB(frames[frame][0] / 255.0,
                                                 frames[frame][1] / 255.0,
                                                 frames[frame][2] / 255.0, 1);
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            self.root.backgroundColor = color;
            [CATransaction commit];
            [CATransaction flush];
            CGColorRelease(color);
            uint32_t commit = self.context.commitId;
            BOOL acknowledged = commit != previous &&
                [self.context waitForCommitId:commit timeout:0.5];
            BOOL rendering = [self.context waitForRenderingWithTimeout:0.5];
            sceneLog("RuntimeSceneHost display marker frame=%d rgb=%u,%u,%u context=%u "
                     "requested-display=%u returned-display=%u commit=%u->%u acknowledged=%d rendered=%d\n",
                     frame, frames[frame][0], frames[frame][1], frames[frame][2],
                     self.context.contextId, display.displayId, self.context.displayId,
                     previous, commit, acknowledged, rendering);
            previous = commit;
            anyAcknowledged = anyAcknowledged || acknowledged;
            if (frame == 1 && gDismissBootUI)
                dismissInterstitialOverlayForExperiment();
            NSDate *delay = [NSDate dateWithTimeIntervalSinceNow:0.5];
            [[NSRunLoop currentRunLoop] runUntilDate:delay];
        }
        sceneLog("RuntimeSceneHost display marker done context=%u requested-display=%u returned-display=%u "
                 "commit=%u acknowledged=%d\n",
                 self.context.contextId, display.displayId, self.context.displayId,
                 self.context.commitId, anyAcknowledged);
        if (self.context.displayId != display.displayId)
            return EXDEV;
        return anyAcknowledged ? 0 : ETIMEDOUT;
    }
    return self.context.displayId == display.displayId ? 0 : EXDEV;
}

- (int)connectDisplay {
    return [self connectDisplayWithMarker:NO];
}

- (int)submitAuxContext:(uint32_t)child display:(uint32_t)display scale:(CGFloat)scale
                      peer:(pid_t)peer cluster:(BOOL)cluster {
    if (peer <= 0 || !self.bundleByPID[@(peer)])
        return EPERM;
    if (!self.context) {
        int error = [self connectDisplay];
        if (error) {
            [self.context invalidate];
            self.context = nil;
            return error;
        }
    }
    if (child == self.context.contextId || (display != 0 && display != self.context.displayId))
        return EINVAL;
    NSMutableDictionary<NSNumber *, CALayer *> *map = cluster ? self.clusterLayersByPID : self.dashboardLayersByPID;
    CALayer *existingLayer = map[@(peer)];
    if (existingLayer && existingLayer.contextId != child)
        return EBUSY;
    BOOL preview = [[NSFileManager defaultManager] fileExistsAtPath:
        cluster ? @"/private/var/tmp/runtime-show-cluster" : @"/private/var/tmp/runtime-show-dashboard"];
    Class hostClass = NSClassFromString(@"CALayerHost");
    if (![hostClass isSubclassOfClass:CALayer.class] ||
        ![hostClass instancesRespondToSelector:@selector(setContextId:)])
        return ENOTSUP;
    if (!existingLayer) {
        CALayer *layer = [hostClass layer];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.frame = self.root.bounds;
        if (scale > 0 && self.root && scale != self.root.contentsScale) {
            CGRect displayBounds = nativeDisplay().bounds;
            CGFloat displayScale = self.root.contentsScale > 0 ? self.root.contentsScale : 1;
            CGFloat factor = scale / displayScale;
            layer.bounds = (CGRect){CGPointZero,
                {displayBounds.size.width / scale, displayBounds.size.height / scale}};
            layer.anchorPoint = CGPointZero;
            layer.position = CGPointZero;
            layer.transform = CATransform3DMakeScale(factor, factor, 1);
        }
        layer.contextId = child;
        layer.hitTestsAsOpaque = NO;
        layer.hidden = !preview;
        map[@(peer)] = layer;
        [self.root addSublayer:layer];
        self.context.layer = self.root;
        [CATransaction commit];
        [CATransaction flush];
    } else {
        existingLayer.hidden = !preview;
        if (preview)
            [self.root addSublayer:existingLayer];
    }
    if (preview) {
        for (NSNumber *key in self.layersByPID)
            self.layersByPID[key].hidden = YES;
        CALayer *layer = map[@(peer)];
        layer.hidden = NO;
        [self.root addSublayer:layer];
        self.hostLayer = layer;
    }
    uint32_t parentCommit = self.context.commitId;
    BOOL acknowledged = parentCommit &&
        [self.context waitForCommitId:parentCommit timeout:0.25];
    BOOL rendering = [self.context waitForRenderingWithTimeout:0.25];
    sceneLog("RuntimeSceneHost aux attach kind=%s pid=%d child=%u parent=%u acknowledged=%d rendered=%d preview=%d\n",
             cluster ? "cluster" : "dashboard", peer, child, parentCommit, acknowledged, rendering, preview);
    return acknowledged ? 0 : ETIMEDOUT;
}

- (int)submitContext:(uint32_t)child display:(uint32_t)display
              commit:(uint32_t)commit scale:(CGFloat)scale peer:(pid_t)peer {
    if (peer <= 0 || !self.bundleByPID[@(peer)])
        return EPERM;
    if (!self.context) {
        int error = [self connectDisplay];
        if (error) {
            [self.context invalidate];
            self.context = nil;
            return error;
        }
    }
    if (peer <= 0 || child == self.context.contextId ||
        (display != 0 && display != self.context.displayId))
        return EINVAL;
    CALayer *existingLayer = self.layersByPID[@(peer)];
    if (existingLayer && existingLayer.contextId != child)
        return EBUSY;
    if (self.lastCommit && commit < self.lastCommit)
        return EINVAL;

    Class hostClass = NSClassFromString(@"CALayerHost");
    if (![hostClass isSubclassOfClass:CALayer.class] ||
        ![hostClass instancesRespondToSelector:@selector(setContextId:)]) {
        sceneLog("RuntimeSceneHost native CALayerHost unavailable\n");
        return ENOTSUP;
    }

    if (!existingLayer) {
        CALayer *layer = [hostClass layer];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.frame = self.root.bounds;
        if (scale > 0 && self.root && scale != self.root.contentsScale) {
            CGRect displayBounds = nativeDisplay().bounds;
            CGFloat displayScale = self.root.contentsScale > 0 ? self.root.contentsScale : 1;
            CGFloat factor = scale / displayScale;
            layer.bounds = (CGRect){CGPointZero,
                {displayBounds.size.width / scale, displayBounds.size.height / scale}};
            layer.anchorPoint = CGPointZero;
            layer.position = CGPointZero;
            layer.transform = CATransform3DMakeScale(factor, factor, 1);
            sceneLog("RuntimeSceneHost host layer scale=%.2f factor=%.2f bounds=%.0fx%.0f root=%.0fx%.0f\n",
                     scale, factor, layer.bounds.size.width,
                     layer.bounds.size.height, self.root.bounds.size.width,
                     self.root.bounds.size.height);
        }
        layer.contextId = child;
        layer.hitTestsAsOpaque = NO;
        layer.hidden = YES;
        self.layersByPID[@(peer)] = layer;
        [self.root addSublayer:layer];
        self.context.layer = self.root;
        [CATransaction commit];
        [CATransaction flush];
        self.hostLayer = layer;
    }
    if (peer == self.owner)
        showLayerForPID(self, peer);
    if (self.usesDefaultShell && !self.sensorMode) {
        id mode = [NSClassFromString(@"BKSHIDUISensorMode") buildModeForReason:@"RuntimeSceneHost foreground display" builder:^(id value) {
            [value setDigitizerEnabled:YES];
            [value setProximityDetectionMode:0];
        }];
        self.sensorMode = [[NSClassFromString(@"BKSHIDUISensorService") sharedInstance] requestUISensorMode:mode];
        sceneLog("RuntimeSceneHost requested sensor %s assertion=%s\n", [[mode description] UTF8String], [[self.sensorMode description] UTF8String]);
    }
    id activeScene = self.scenesByPID[@(peer)] ?: self.foregroundScene;
    [activeScene ui_setHitTestsAsOpaque:YES];
    self.lastCommit = commit;
    uint32_t parentCommit = self.context.commitId;
    BOOL acknowledged = parentCommit &&
        [self.context waitForCommitId:parentCommit timeout:0.25];
    BOOL rendering = [self.context waitForRenderingWithTimeout:0.25];
    sceneLog(
            "RuntimeSceneHost native attach pid=%d child=%u child-commit=%u parent=%u parent-commit=%u acknowledged=%d rendered=%d\n",
            peer, child, commit, self.context.contextId, parentCommit, acknowledged, rendering);
    return acknowledged ? 0 : ETIMEDOUT;
}

- (void)releaseWindowForPID:(pid_t)peer {
    CALayer *layer = self.layersByPID[@(peer)];
    if (layer) {
        [layer removeFromSuperlayer];
        [self.layersByPID removeObjectForKey:@(peer)];
    }
    [self.scenesByPID removeObjectForKey:@(peer)];
    [self.dashboardScenesByPID removeObjectForKey:@(peer)];
    [self.clusterScenesByPID removeObjectForKey:@(peer)];
    CALayer *dashLayer = self.dashboardLayersByPID[@(peer)];
    if (dashLayer) { [dashLayer removeFromSuperlayer]; [self.dashboardLayersByPID removeObjectForKey:@(peer)]; }
    CALayer *clusterLayer = self.clusterLayersByPID[@(peer)];
    if (clusterLayer) { [clusterLayer removeFromSuperlayer]; [self.clusterLayersByPID removeObjectForKey:@(peer)]; }
    [self.bundleByPID removeObjectForKey:@(peer)];
    if (self.owner != peer)
        return;
    RBRecord app = self.foregroundApp;
    if (app.pid == peer) {
        int result = rb_call(RB_RELEASE, &app, MACH_PORT_NULL);
        sceneLog("RuntimeSceneHost RuntimeBoard release pid=%d result=%d\n", peer, result);
    }
    pid_t fallback = 0;
    for (NSNumber *key in self.layersByPID) {
        if (key.intValue != peer) { fallback = key.intValue; break; }
    }
    self.owner = fallback;
    self.bundleIdentifier = fallback ? self.bundleByPID[@(fallback)] : nil;
    self.foregroundApp = (RBRecord){0};
    self.foregroundScene = nil;
    self.lastCommit = 0;
    if (fallback) {
        showLayerForPID(self, fallback);
        RBRecord next = {.role = RB_APP, .pid = fallback};
        if (!rb_call(RB_QUERY, &next, MACH_PORT_NULL))
            rb_call(RB_ACQUIRE, &next, MACH_PORT_NULL);
        self.foregroundApp = next;
        return;
    }
    [self.context invalidate];
    self.context = nil;
    self.root = nil;
    self.hostLayer = nil;
}

@end

static void attachForegroundLayer(RuntimeSceneHost *host, pid_t pid, uint32_t generation, int attempt);

static void waitForDesktopReadyThenAttach(RuntimeSceneHost *host, pid_t pid, uint32_t generation, int attempt) {
    if (host.owner != pid || host.foregroundApp.generation != generation)
        return;
    BOOL ready = [[NSFileManager defaultManager] fileExistsAtPath:@"/private/var/tmp/runtime-carplay-desktop.ready"];
    if (ready || attempt >= 120) {
        sceneLog("RuntimeSceneHost desktop ready file=%d attempt=%d\n", ready ? 1 : 0, attempt);
        attachForegroundLayer(host, pid, generation, 0);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        waitForDesktopReadyThenAttach(host, pid, generation, attempt + 1);
    });
}

static void attachForegroundLayer(RuntimeSceneHost *host, pid_t pid, uint32_t generation, int attempt) {
    if (host.owner != pid || host.foregroundApp.generation != generation)
        return;
    id activeScene = host.scenesByPID[@(pid)];
    for (id layer in [[activeScene layerManager] layers]) {
        sceneLog("RuntimeSceneHost scene layer pid=%d class=%s context=%u keyboard=%d proxy=%d\n",
                 pid, class_getName(object_getClass(layer)), [layer contextID],
                 [layer isKeyboardLayer], [layer isKeyboardProxyLayer]);
    }
    for (id layer in [[activeScene layerManager] layers]) {
        uint32_t context = [layer contextID];
        if (!context || [layer isKeyboardLayer] || [layer isKeyboardProxyLayer])
            continue;
        Class<SceneScreen> screenClass = (Class<SceneScreen>)NSClassFromString(@"UIScreen");
        id<SceneScreen> screen = [screenClass mainScreen];
        CGFloat scale = gDisplayConfiguration ?
            [(id<SceneDisplayConfiguration>)gDisplayConfiguration pointScale] : [screen scale];
        int result = [host submitContext:context display:0 commit:0 scale:scale peer:pid];
        sceneLog("RuntimeSceneHost native scene layer pid=%d context=%u result=%d\n", pid, context, result);
        if (!result) {
            [[NSFileManager defaultManager] createFileAtPath:@"/private/var/tmp/runtime-scene-host.attached"
                                                    contents:[NSData data] attributes:nil];
            return;
        }
        break;
    }
    if (attempt < 30)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            attachForegroundLayer(host, pid, generation, attempt + 1);
        });
}

static Class carPlayUISpecificationClass(NSString *name) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *paths[] = {
            "/System/Library/PrivateFrameworks/CarPlayUI.framework/CarPlayUI",
            "/System/Library/PrivateFrameworks/CarPlayUIServices.framework/CarPlayUIServices",
            "/System/Library/PrivateFrameworks/CarPlayServices.framework/CarPlayServices",
            "/System/Library/PrivateFrameworks/CarPlaySupport.framework/CarPlaySupport",
            "/System/Library/Frameworks/CarPlay.framework/CarPlay",
        };
        for (unsigned i = 0; i < sizeof(paths) / sizeof(paths[0]); i++)
            dlopen(paths[i], RTLD_NOW | RTLD_GLOBAL);
    });
    Class cls = NSClassFromString(name);
    if (!cls)
        sceneLog("RuntimeSceneHost specification unavailable %s\n", name.UTF8String);
    return cls;
}

static Class templateSceneSpecificationClass(void) {
    return carPlayUISpecificationClass(@"CPUITemplateApplicationSceneSpecification");
}

static void attachAuxSceneLayer(RuntimeSceneHost *host, pid_t pid, uint32_t generation,
                                id scene, BOOL cluster, int attempt);

static void createAuxiliaryCarPlayScene(RuntimeSceneHost *host, pid_t pid, uint32_t generation,
                                        NSString *bundle, id workspace, id client,
                                        id config, CGRect frame,
                                        NSString *specName, NSString *roleName, BOOL cluster) {
    Class specClass = carPlayUISpecificationClass(specName);
    if (!specClass) {
        sceneLog("RuntimeSceneHost aux scene spec missing %s\n", specName.UTF8String);
        return;
    }
    NSString *sceneIdentifier = [bundle stringByAppendingString:cluster ? @".cluster" : @".dashboard"];
    id identity = [NSClassFromString(@"FBSSceneIdentity") identityForIdentifier:sceneIdentifier
                                                           workspaceIdentifier:bundle];
    id definition = [NSClassFromString(@"FBSSceneDefinition") definition];
    [definition setIdentity:identity];
    [definition setClientIdentity:client];
    [definition setSpecification:[specClass specification]];
    sceneLog("RuntimeSceneHost creating %s scene %s\n", cluster ? "cluster" : "dashboard",
             [definition description].UTF8String);
    id scene = [workspace createSceneWithDefinition:definition];
    if (!scene) {
        sceneLog("RuntimeSceneHost %s scene creation failed\n", cluster ? "cluster" : "dashboard");
        return;
    }
    [scene configureParameters:^(id parameters) {
        [parameters setDisplay:config];
        [parameters updateSettingsWithBlock:^(id settings) {
            [settings setFrame:frame];
            [settings setInterfaceOrientation:1];
            [settings setForeground:YES];
            [settings setOccluded:NO];
            [settings setPeripheryInsets:[gDisplayContext peripheryInsets]];
            [settings setSafeAreaInsetsPortrait:[gDisplayContext safeAreaInsetsPortrait]];
            [settings setSafeAreaInsetsLandscapeLeft:[gDisplayContext safeAreaInsetsLandscapeLeft]];
            [settings setSafeAreaInsetsLandscapeRight:[gDisplayContext safeAreaInsetsLandscapeRight]];
            [settings setSafeAreaInsetsPortraitUpsideDown:[gDisplayContext safeAreaInsetsPortraitUpsideDown]];
            [settings setHomeAffordanceOverlayAllowance:[gDisplayContext homeAffordanceOverlayAllowance]];
            [settings setSystemMinimumMargin:[gDisplayContext systemMinimumMargin]];
        }];
    }];
    if (cluster) host.clusterScenesByPID[@(pid)] = scene;
    else host.dashboardScenesByPID[@(pid)] = scene;
    sceneLog("RuntimeSceneHost %s scene stored bundle=%s pid=%d role=%s\n",
             cluster ? "cluster" : "dashboard", bundle.UTF8String, pid, roleName.UTF8String);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (host.owner != pid || host.foregroundApp.generation != generation)
            return;
        id current = cluster ? host.clusterScenesByPID[@(pid)] : host.dashboardScenesByPID[@(pid)];
        if (current != scene)
            return;
        sceneLog("RuntimeSceneHost activating %s scene pid=%d\n", cluster ? "cluster" : "dashboard", pid);
        [scene activateWithTransitionContext:nil];
        attachAuxSceneLayer(host, pid, generation, scene, cluster, 0);
    });
}

static void attachAuxSceneLayer(RuntimeSceneHost *host, pid_t pid, uint32_t generation,
                                id activeScene, BOOL cluster, int attempt) {
    if (host.owner != pid || host.foregroundApp.generation != generation)
        return;
    for (id layer in [[activeScene layerManager] layers]) {
        sceneLog("RuntimeSceneHost aux scene layer kind=%s pid=%d class=%s context=%u keyboard=%d proxy=%d\n",
                 cluster ? "cluster" : "dashboard", pid, class_getName(object_getClass(layer)),
                 [layer contextID], [layer isKeyboardLayer], [layer isKeyboardProxyLayer]);
    }
    for (id layer in [[activeScene layerManager] layers]) {
        uint32_t context = [layer contextID];
        if (!context || [layer isKeyboardLayer] || [layer isKeyboardProxyLayer])
            continue;
        Class<SceneScreen> screenClass = (Class<SceneScreen>)NSClassFromString(@"UIScreen");
        id<SceneScreen> screen = [screenClass mainScreen];
        CGFloat scale = gDisplayConfiguration ?
            [(id<SceneDisplayConfiguration>)gDisplayConfiguration pointScale] : [screen scale];
        int result = [host submitAuxContext:context display:0 scale:scale peer:pid cluster:cluster];
        sceneLog("RuntimeSceneHost native aux scene layer kind=%s pid=%d context=%u result=%d\n",
                 cluster ? "cluster" : "dashboard", pid, context, result);
        if (!result)
            return;
        break;
    }
    if (attempt < 30)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            attachAuxSceneLayer(host, pid, generation, activeScene, cluster, attempt + 1);
        });
}

static void resolveLaunchedApp(RuntimeSceneHost *host, NSString *bundle, int attempt) {
    if (attempt >= 100) {
        sceneLog("RuntimeSceneHost launched app resolution timeout bundle=%s\n", bundle.UTF8String);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        RBRecord alt = {.role = RB_APP};
        int error = rb_call(RB_QUERY_ALT, &alt, MACH_PORT_NULL);
        if (attempt == 0 || attempt == 10 || attempt == 50 || attempt == 99)
            sceneLog("RuntimeSceneHost alt query attempt=%d error=%d pid=%d\n", attempt, error, alt.pid);
        if (error || !alt.pid) {
            resolveLaunchedApp(host, bundle, attempt + 1);
            return;
        }
        Class<SceneProcessManager> cls = (Class)NSClassFromString(@"FBProcessManager");
        id<SceneClientProcess> process = [[cls sharedInstance] processForPID:alt.pid];
        sceneLog("RuntimeSceneHost launched app resolved bundle=%s pid=%d generation=%u native-process=%d attempt=%d\n",
                 bundle.UTF8String, alt.pid, alt.generation, process != nil, attempt);
        if (!process) {
            resolveLaunchedApp(host, bundle, attempt + 1);
            return;
        }
        host.bundleByPID[@(alt.pid)] = bundle;
        recordRecentApplication(bundle);
        workspaceForBundle(host, bundle);
        int acquire = rb_call(RB_ACQUIRE, &alt, MACH_PORT_NULL);
        sceneLog("RuntimeSceneHost alternate foreground pid=%d bundle=%s acquire=%d\n",
                 alt.pid, bundle.UTF8String, acquire);
        host.foregroundApp = alt;
        host.owner = alt.pid;
        host.bundleIdentifier = bundle;
        activateForegroundScene(host, alt.pid, bundle);
    });
}

static void activateForegroundScene(RuntimeSceneHost *host, pid_t pid, NSString *identifier) {
    uint32_t generation = host.foregroundApp.generation;
    dispatch_block_t activate = ^{
        Class<SceneProcessManager> cls = (Class)NSClassFromString(@"FBProcessManager");
        id<SceneClientProcess> process = [[cls sharedInstance] processForPID:pid];
        if (!process || host.owner != pid || host.foregroundApp.generation != generation || host.scenesByPID[@(pid)]) {
            sceneLog("RuntimeSceneHost activation skipped pid=%d native-process=%d existing-scene=%d\n",
                     pid, process != nil, host.scenesByPID[@(pid)] != nil);
            if (host.owner == pid && host.scenesByPID[@(pid)])
                showLayerForPID(host, pid);
            return;
        }
        NSString *bundle = host.bundleByPID[@(pid)] ?: identifier;
        id<SceneNamedWorkspace> workspace = workspaceForBundle(host, bundle);
        if (!workspace) return;
        id client = [NSClassFromString(@"FBSSceneClientIdentity") identityForInjectedEndpointToProcessIdentity:process.identity];
        NSString *sceneIdentifier = [bundle stringByAppendingString:@".main"];
        id identity = [NSClassFromString(@"FBSSceneIdentity") identityForIdentifier:sceneIdentifier workspaceIdentifier:bundle];
        id definition = [NSClassFromString(@"FBSSceneDefinition") definition];
        [definition setIdentity:identity];
        [definition setClientIdentity:client];
        [definition setSpecification:[NSClassFromString(@"UIApplicationSceneSpecification") specification]];
        sceneLog("RuntimeSceneHost creating scene %s\n", [definition description].UTF8String);
        id scene = [workspace createSceneWithDefinition:definition];
        sceneLog("RuntimeSceneHost created scene %s internal=%s\n", [scene description].UTF8String, [identity internalWorkspaceIdentifier].UTF8String);
        if (!scene)
            return;
        id<SceneDisplay> display = nativeDisplay();
        id<SceneDisplayConfiguration> config = gDisplayConfiguration ?: [[NSClassFromString(@"FBSDisplayConfiguration") alloc] initWithCADisplay:display];
        CGFloat scale = [config pointScale];
        sceneLog("RuntimeSceneHost scene display configuration pointScale=%.2f bounds=%.0fx%.0f\n",
                 scale, display.bounds.size.width, display.bounds.size.height);
        if (scale <= 0) return;
        CGRect frame = CGRectApplyAffineTransform(display.bounds, CGAffineTransformMakeScale(1/scale, 1/scale));
        [scene configureParameters:^(id parameters) {
            [parameters setDisplay:config];
            [parameters updateSettingsWithBlock:^(id settings) {
                [settings setFrame:frame];
                [settings setInterfaceOrientation:1];
                [settings setForeground:YES];
                [settings setOccluded:NO];
                [settings setPeripheryInsets:[gDisplayContext peripheryInsets]];
                [settings setSafeAreaInsetsPortrait:[gDisplayContext safeAreaInsetsPortrait]];
                [settings setSafeAreaInsetsLandscapeLeft:[gDisplayContext safeAreaInsetsLandscapeLeft]];
                [settings setSafeAreaInsetsLandscapeRight:[gDisplayContext safeAreaInsetsLandscapeRight]];
                [settings setSafeAreaInsetsPortraitUpsideDown:[gDisplayContext safeAreaInsetsPortraitUpsideDown]];
                [settings setHomeAffordanceOverlayAllowance:[gDisplayContext homeAffordanceOverlayAllowance]];
                [settings setSystemMinimumMargin:[gDisplayContext systemMinimumMargin]];

            }];
        }];
        host.foregroundScene = scene;
        host.scenesByPID[@(pid)] = scene;
        sceneLog("RuntimeSceneHost app bundle=%s pid=%d scene stored\n", bundle.UTF8String, pid);

        [scene activateWithTransitionContext:nil];
        if (host.usesDefaultShell) {
            // Only the local display fixture owns auxiliary scenes. External
            // workspaces supply their own scene definitions and endpoints.
            if (access("/usr/local/lib/libRuntimeCarPlayDesktop.dylib", F_OK) != 0) {
                attachForegroundLayer(host, pid, generation, 0);
            } else if ([bundle isEqualToString:host.sceneWorkspace.workspaceIdentifier]) {
                waitForDesktopReadyThenAttach(host, pid, generation, 0);
            } else if (templateSceneSpecificationClass()) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (host.owner != pid || host.foregroundApp.generation != generation ||
                        host.scenesByPID[@(pid)] != scene)
                        return;
                    NSString *carSceneIdentifier = [bundle stringByAppendingString:@".carplay"];
                    id carIdentity = [NSClassFromString(@"FBSSceneIdentity") identityForIdentifier:carSceneIdentifier
                                                                              workspaceIdentifier:bundle];
                    id carDefinition = [NSClassFromString(@"FBSSceneDefinition") definition];
                    [carDefinition setIdentity:carIdentity];
                    [carDefinition setClientIdentity:client];
                    [carDefinition setSpecification:[templateSceneSpecificationClass() specification]];
                    sceneLog("RuntimeSceneHost creating CarPlay scene %s\n", [carDefinition description].UTF8String);
                    id carScene = [workspace createSceneWithDefinition:carDefinition];
                    if (!carScene) {
                        sceneLog("RuntimeSceneHost CarPlay scene creation failed; attaching application scene\n");
                        attachForegroundLayer(host, pid, generation, 0);
                        return;
                    }
                    [carScene configureParameters:^(id parameters) {
                        [parameters setDisplay:config];
                        [parameters updateSettingsWithBlock:^(id settings) {
                            [settings setFrame:frame];
                            [settings setInterfaceOrientation:1];
                            [settings setForeground:YES];
                            [settings setOccluded:NO];
                            [settings setPeripheryInsets:[gDisplayContext peripheryInsets]];
                            [settings setSafeAreaInsetsPortrait:[gDisplayContext safeAreaInsetsPortrait]];
                            [settings setSafeAreaInsetsLandscapeLeft:[gDisplayContext safeAreaInsetsLandscapeLeft]];
                            [settings setSafeAreaInsetsLandscapeRight:[gDisplayContext safeAreaInsetsLandscapeRight]];
                            [settings setSafeAreaInsetsPortraitUpsideDown:[gDisplayContext safeAreaInsetsPortraitUpsideDown]];
                            [settings setHomeAffordanceOverlayAllowance:[gDisplayContext homeAffordanceOverlayAllowance]];
                            [settings setSystemMinimumMargin:[gDisplayContext systemMinimumMargin]];
                        }];
                    }];
                    host.foregroundScene = carScene;
                    host.scenesByPID[@(pid)] = carScene;
                    sceneLog("RuntimeSceneHost CarPlay scene stored bundle=%s pid=%d\n", bundle.UTF8String, pid);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_MSEC),
                                   dispatch_get_main_queue(), ^{
                        if (host.owner != pid || host.foregroundApp.generation != generation ||
                            host.scenesByPID[@(pid)] != carScene)
                            return;
                        sceneLog("RuntimeSceneHost activating CarPlay scene pid=%d\n", pid);
                        [carScene activateWithTransitionContext:nil];
                        attachForegroundLayer(host, pid, generation, 0);
                        createAuxiliaryCarPlayScene(host, pid, generation, bundle, workspace, client, config, frame,
                            @"CPUITemplateDashboardSceneSpecification",
                            @"CPTemplateApplicationDashboardSceneSessionRoleApplication", NO);
                        createAuxiliaryCarPlayScene(host, pid, generation, bundle, workspace, client, config, frame,
                            @"CPUITemplateInstrumentClusterSceneSpecification",
                            @"CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication", YES);
                    });
                });
            } else {
                attachForegroundLayer(host, pid, generation, 0);
            }
        }
        sceneLog("RuntimeSceneHost native activation requested pid=%d generation=%u scene=%s\n",
                 pid, generation, sceneIdentifier.UTF8String);
    };
    if (host.usesDefaultShell)
        dispatch_async(dispatch_get_main_queue(), activate);
    else
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), activate);
}

static void handleMessage(RuntimeSceneHost *host, xpc_connection_t peer,
                          pid_t pid, xpc_object_t message) {
    if (xpc_get_type(message) == XPC_TYPE_ERROR) {
        if (message == XPC_ERROR_CONNECTION_INVALID)
            [host releaseWindowForPID:pid];
        return;
    }
    if (xpc_get_type(message) != XPC_TYPE_DICTIONARY)
        return;
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    const char *op = xpc_dictionary_get_string(message, "op");
    if (op && !strcmp(op, "launch-app")) {
        const char *bundle = xpc_dictionary_get_string(message, "bundle-id");
        int error = EINVAL;
        NSString *requestedBundle = bundle ? [NSString stringWithUTF8String:bundle] : nil;
        for (NSNumber *key in host.bundleByPID) {
            if (![host.bundleByPID[key] isEqualToString:requestedBundle]) continue;
            pid_t existing = key.intValue;
            RBRecord record = {.role = RB_APP, .pid = existing};
            if (rb_call(RB_QUERY, &record, MACH_PORT_NULL)) continue;
            host.owner = existing;
            host.bundleIdentifier = requestedBundle;
            host.foregroundApp = record;
            recordRecentApplication(requestedBundle);
            showLayerForPID(host, existing);
            sceneLog("RuntimeSceneHost launch-app reused existing bundle=%s pid=%d\n",
                     bundle, existing);
            if (reply) {
                xpc_dictionary_set_bool(reply, "accepted", true);
                xpc_dictionary_set_int64(reply, "error", 0);
                xpc_connection_send_message(peer, reply);
            }
            return;
        }
        if (bundle && strlen(bundle) < RB_LAUNCH_PAYLOAD_MAX) {
            workspaceForBundle(host, [NSString stringWithUTF8String:bundle]);
            size_t size = sizeof(mach_msg_header_t) + strlen(bundle) + 1;
            mach_msg_header_t *header = calloc(1, size);
            if (header) {
                header->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
                header->msgh_remote_port = bootstrap_port;
                header->msgh_size = (mach_msg_size_t)size;
                header->msgh_id = RB_LAUNCH_APP;
                memcpy(header + 1, bundle, strlen(bundle) + 1);
                kern_return_t kr = mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, header->msgh_size,
                                            0, MACH_PORT_NULL, 1000, MACH_PORT_NULL);
                error = kr == KERN_SUCCESS ? 0 : EIO;
                free(header);
            }
        }
        sceneLog("RuntimeSceneHost launch-app bundle=%s error=%d\n", bundle ?: "(nil)", error);
        if (!error && bundle)
            resolveLaunchedApp(host, [NSString stringWithUTF8String:bundle], 0);
        if (reply) {
            xpc_dictionary_set_bool(reply, "accepted", error == 0);
            xpc_dictionary_set_int64(reply, "error", error);
            xpc_connection_send_message(peer, reply);
        }
        return;
    }
    if (op && !strcmp(op, "activate-app")) {
        const char *bundle = xpc_dictionary_get_string(message, "bundle-id");
        NSString *identifier = bundle ? [NSString stringWithUTF8String:bundle] : nil;
        pid_t target = 0;
        for (NSNumber *key in host.bundleByPID)
            if ([host.bundleByPID[key] isEqualToString:identifier]) { target = key.intValue; break; }
        int error = ESRCH;
        if (target) {
            RBRecord record = {.role = RB_APP, .pid = target};
            error = rb_call(RB_QUERY, &record, MACH_PORT_NULL);
            if (!error) error = rb_call(RB_ACQUIRE, &record, MACH_PORT_NULL);
            if (!error) {
                host.owner = target;
                host.bundleIdentifier = identifier;
                host.foregroundApp = record;
                recordRecentApplication(identifier);
                showLayerForPID(host, target);
                error = 0;
            }
        }
        sceneLog("RuntimeSceneHost activate-app bundle=%s pid=%d error=%d\n", bundle ?: "(nil)", target, error);
        if (reply) {
            xpc_dictionary_set_bool(reply, "accepted", error == 0);
            xpc_dictionary_set_int64(reply, "error", error);
            xpc_connection_send_message(peer, reply);
        }
        return;
    }
    if (op && !strcmp(op, "foreground-request")) {
        if (!reply)
            return;
        const char *bundle = xpc_dictionary_get_string(message, "bundle-id");
        NSString *identifier = bundle ? [NSString stringWithUTF8String:bundle] : nil;
        if (identifier.length) host.bundleByPID[@(pid)] = identifier;
        [host requestForegroundForBundle:identifier peer:pid reply:reply];
        activateForegroundScene(host, pid, identifier);
        xpc_connection_send_message(peer, reply);
        return;
    }
    uint64_t context = xpc_dictionary_get_uint64(message, "context-id");
    uint64_t display = xpc_dictionary_get_uint64(message, "display-id");
    uint64_t commit = xpc_dictionary_get_uint64(message, "commit-id");
    double scale = xpc_dictionary_get_double(message, "scale");
    xpc_object_t displayValue = xpc_dictionary_get_value(message, "display-id");
    int error = EINVAL;
    if (op && !strcmp(op, "window-context") && context && commit &&
        context <= UINT32_MAX && display <= UINT32_MAX && commit <= UINT32_MAX &&
        displayValue && xpc_get_type(displayValue) == XPC_TYPE_UINT64) {
        error = [host submitContext:(uint32_t)context display:(uint32_t)display
                             commit:(uint32_t)commit scale:(CGFloat)scale peer:pid];
    }
    sceneLog("RuntimeSceneHost window-context result=%d\n", error);
    if (reply) {
        xpc_dictionary_set_uint64(reply, "context-id", context);
        xpc_dictionary_set_bool(reply, "accepted", error == 0);
        xpc_dictionary_set_int64(reply, "error", error);
        xpc_connection_send_message(peer, reply);
    }
}

static BOOL loadFrontBoardFrameworks(void) {
    const char *frameworks[] = {"BoardServices", "FrontBoardServices", "FrontBoard"};
    for (size_t i = 0; i < sizeof frameworks / sizeof *frameworks; ++i) {
        char path[256];
        snprintf(path, sizeof path,
                 "/System/Library/PrivateFrameworks/%s.framework/%s",
                 frameworks[i], frameworks[i]);
        if (!dlopen(path, RTLD_NOW | RTLD_LOCAL)) {
            sceneLog("RuntimeSceneHost interface load %s: %s\n", frameworks[i], dlerror());
            return NO;
        }
    }
    return YES;
}

static id startNativeWorkspace(void) {
    if (!loadFrontBoardFrameworks())
        return nil;
    Class<SceneWorkspaceDomain> cls =
        (Class<SceneWorkspaceDomain>)NSClassFromString(@"FBWorkspaceDomain");
    if (![cls respondsToSelector:@selector(startWorkspaceDomainListener)]) {
        sceneLog("RuntimeSceneHost FBWorkspaceDomain listener method unavailable\n");
        return nil;
    }

    sceneLog("RuntimeSceneHost starting native FBWorkspaceDomain listener\n");
    id domain = [cls startWorkspaceDomainListener];
    sceneLog("RuntimeSceneHost native workspace domain result=%s\n",
             domain ? object_getClassName(domain) : "(nil)");
    return domain;
}

@interface NSObject (RuntimeDisplayConfiguration)
- (id)currentMode;
- (id)_copyWithOverrideSize:(CGSize)size scale:(CGFloat)scale;
- (id)copyWithOverrideMode:(id)mode;
- (id)mainDisplayContext;
- (id)deviceContext;
- (id)persistedSceneIdentifiers;
- (BOOL)supportAppSceneRequests;
- (void)setDisplayConfiguration:(id)configuration;
- (id)initWithDisplayConfiguration:(id)configuration;
- (id)initWithDisplayConfiguration:(id)configuration displayEdgeInfo:(id)edges;
+ (id)defaultDisplayEdgeInfoForceInsets:(BOOL)force;
- (id)initWithMainDisplayContext:(id)main launchDisplayContext:(id)launch
                  deviceContext:(id)device persistedSceneIdentifiers:(id)identifiers
        supportAppSceneRequests:(BOOL)support;
@end

static BOOL configureDisplayScale(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL);
    mach_port_t (*entryFromPath)(mach_port_t, const char *) = dlsym(iokit, "IORegistryEntryFromPath");
    CFTypeRef (*copyProperty)(mach_port_t, CFStringRef, CFAllocatorRef, unsigned) =
        dlsym(iokit, "IORegistryEntryCreateCFProperty");
    kern_return_t (*releaseEntry)(mach_port_t) = dlsym(iokit, "IOObjectRelease");
    if (!entryFromPath || !copyProperty || !releaseEntry) return NO;
    mach_port_t chosen = entryFromPath(MACH_PORT_NULL, "IODeviceTree:/chosen");
    id value = CFBridgingRelease(copyProperty(chosen, CFSTR("display-scale"), NULL, 0));
    if (chosen) releaseEntry(chosen);
    uint32_t scale = 0;
    if ([value isKindOfClass:NSData.class] && [value length] == sizeof scale)
        [value getBytes:&scale length:sizeof scale];
    id<SceneDisplay> display = nativeDisplay();
    id configuration = [[NSClassFromString(@"FBSDisplayConfiguration") alloc] initWithCADisplay:display];
    if (!scale || !configuration) return NO;
    CGSize size = CGSizeMake(display.bounds.size.width / scale, display.bounds.size.height / scale);
    id mode = [[configuration currentMode] _copyWithOverrideSize:size scale:scale];
    gDisplayConfiguration = [configuration copyWithOverrideMode:mode];
    sceneLog("RuntimeSceneHost configured display scale=%u logical=%.0fx%.0f configuration=%s\n",
             scale, size.width, size.height, [gDisplayConfiguration description].UTF8String);
    return gDisplayConfiguration != nil;
}

static id initializeNativeWorkspace(RuntimeSceneHost *host) {
    if (!loadFrontBoardFrameworks())
        return nil;
    if (host.usesDefaultShell) {
        if (!configureDisplayScale()) return nil;
        setenv("XPC_SERVICE_NAME", serviceName, 1);
    }
    // FrontBoard decodes the application's native UIKit scene specification by class name.
    const char *uikit = "/System/Library/Frameworks/UIKit.framework/UIKit";
    if (!dlopen(uikit, RTLD_NOW | RTLD_LOCAL) ||
        !NSClassFromString(@"UIApplicationSceneSpecification")) {
        sceneLog("RuntimeSceneHost native UIKit scene specification unavailable\n");
        return nil;
    }
    const char *path =
        "/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices";
    void *framework = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    id (*initialize)(id<SceneWorkspaceOptions>) =
        framework ? dlsym(framework, "FBSWorkspaceInitialize") : NULL;
    Class<SceneWorkspaceOptions> optionsClass =
        (Class<SceneWorkspaceOptions>)NSClassFromString(@"FBSWorkspaceInitializationOptions");
    if (!initialize || ![optionsClass respondsToSelector:@selector(optionsWithDelegate:)]) {
        sceneLog("RuntimeSceneHost native FBSWorkspaceInitialize interface unavailable\n");
        return nil;
    }
    id<SceneWorkspaceOptions> options = [optionsClass optionsWithDelegate:host];
    if (![options respondsToSelector:@selector(setDefaultShellEndpointEnabled:)] ||
        ![options respondsToSelector:@selector(setEndpointMonitoringEnabled:)]) {
        sceneLog("RuntimeSceneHost native workspace options unavailable\n");
        return nil;
    }
    options.defaultShellEndpointEnabled = NO;
    options.endpointMonitoringEnabled = YES;
    sceneLog("RuntimeSceneHost initializing owned FBSWorkspace with endpoint monitoring\n");
    id workspace = initialize(options);
    sceneLog("RuntimeSceneHost FBSWorkspaceInitialize result=%s\n",
             workspace ? object_getClassName(workspace) : "(nil)");
    if (!workspace)
        return nil;
    if (host.usesDefaultShell) {
        // SpringBoard normally publishes the setup assistant's startup decision
        // for this boot. Let SetupAssistant evaluate the mobile user's settings.
        void *setup = dlopen("/System/Library/PrivateFrameworks/SetupAssistant.framework/SetupAssistant",
                             RTLD_LAZY | RTLD_LOCAL);
        void (*prepare)(void) = setup ? dlsym(setup, "BYSetupAssistantPrepareLaunchSentinel") : NULL;
        bool (*needsSetup)(void) = setup ? dlsym(setup, "BYSetupAssistantNeedsToRun") : NULL;
        if (prepare && needsSetup) {
            prepare();
            sceneLog("RuntimeSceneHost setup assistant required=%d\n", needsSetup());
        }
        id support = [NSClassFromString(@"UISApplicationSupportService") sharedInstance];
        id baseContext = [NSClassFromString(@"UISApplicationInitializationContext") defaultContext];
        id edges = [NSClassFromString(@"UISApplicationSupportDisplayEdgeInfo")
            defaultDisplayEdgeInfoForceInsets:YES];
        id displayContext = gDisplayContext = [[NSClassFromString(@"UISDisplayContext") alloc]
            initWithDisplayConfiguration:gDisplayConfiguration displayEdgeInfo:edges];
        sceneLog("RuntimeSceneHost application display edges=%s\n", [edges description].UTF8String);
        id appContext = [[NSClassFromString(@"UISApplicationInitializationContext") alloc]
            initWithMainDisplayContext:displayContext launchDisplayContext:displayContext
            deviceContext:[baseContext deviceContext]
            persistedSceneIdentifiers:[baseContext persistedSceneIdentifiers]
            supportAppSceneRequests:[baseContext supportAppSceneRequests]];
        sceneLog("RuntimeSceneHost application initialization display=%p context=%p\n",
                 (__bridge void *)displayContext, (__bridge void *)appContext);
        [support setDefaultContext:appContext];
        [support start];
        sceneLog("RuntimeSceneHost native application support started before display initialization\n");
        id (*initializeShell)(void (^)(id)) = dlsym(RTLD_DEFAULT, "FBSystemShellInitialize");
        if (!initializeShell)
            return nil;
        sceneLog("RuntimeSceneHost initializing native FrontBoard system shell\n");
        host.systemShellService = initializeShell(^(id options) {
            sceneLog("RuntimeSceneHost native shell options class=%s\n", object_getClassName(options));
            [options setInitializeReadyForInteraction:YES];
            [options setInitializeDisplayManager:YES];
            [options setShouldWaitForMigrator:NO];
            [options setResetDarkBootState:YES];
        });
        // Clients subscribe before a continuity display is attached. Publish the initial empty layout.
        Class<RuntimeLayoutPublishing> configurationClass = (Class)NSClassFromString(@"FBSDisplayLayoutPublisherConfiguration");
        Class<RuntimeLayoutPublishing> publisherClass = (Class)NSClassFromString(@"FBSDisplayLayoutPublisher");
        id configuration = [configurationClass configurationForContinuityDisplay];
        host.continuityPublisher = [publisherClass publisherWithConfiguration:configuration];
        [host.continuityPublisher activate];
        [host.continuityPublisher flush];
        sceneLog("RuntimeSceneHost continuity layout=%s\n", [[host.continuityPublisher.currentLayout description] UTF8String]);
        sceneLog("RuntimeSceneHost native FrontBoard system shell=%s\n", [[host.systemShellService description] UTF8String]);
    }

    Class<SceneProcessManager> managerClass =
        (Class<SceneProcessManager>)NSClassFromString(@"FBProcessManager");
    if ([managerClass respondsToSelector:@selector(sharedInstance)]) {
        id<SceneProcessManager> manager = [managerClass sharedInstance];
        id<SceneWorkspaceEndpoint> endpoint = [manager respondsToSelector:@selector(incomingWorkspaceEndpoint)]
            ? manager.incomingWorkspaceEndpoint : nil;
        host.workspaceEndpoint = endpoint;
        sceneLog("RuntimeSceneHost native process manager=%s workspace endpoint=%s null=%d\n",
                 manager ? object_getClassName(manager) : "(nil)",
                 endpoint ? object_getClassName(endpoint) : "(nil)",
                 !endpoint || ![endpoint respondsToSelector:@selector(isNullEndpoint)] || endpoint.isNullEndpoint);
    } else {
        sceneLog("RuntimeSceneHost native process manager accessor unavailable\n");
    }
    return workspace;
}

static BOOL configureDefaultShell(RuntimeSceneHost *host, NSString *bundle) {
    // FrontBoard's native workspace and UIKit application support share this BoardServices domain.
    NSDictionary *domains = @{@"com.apple.frontboard": @{
        @"MachName": @(shellService),
        @"Start": @"Automatic",
        @"Multiplexing": @"Default",
        @"Services": @{
            @"com.apple.frontboard.workspace-service": @{},
            @"com.apple.frontboard.layout-monitor": @{},
            @"com.apple.frontboard.system-service": @{},
            @"com.apple.uis.applicationSupportService": @{}
        }
    }};
    NSData *data = [NSJSONSerialization dataWithJSONObject:domains
                           options:0 error:NULL];
    NSString *configuration = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!configuration || setenv("BSServiceDomains", configuration.UTF8String, 1))
        return NO;

    RBRecord app = {.role = RB_APP};
    int error = rb_call(RB_QUERY, &app, MACH_PORT_NULL);
    if (!error)
        error = rb_call(RB_ACQUIRE, &app, MACH_PORT_NULL);
    if (error) {
        sceneLog("RuntimeSceneHost shell foreground reservation failed errno=%d\n", error);
        return NO;
    }
    host.usesDefaultShell = YES;
    host.owner = app.pid;
    host.desktopPID = app.pid;
    host.foregroundApp = app;
    host.bundleIdentifier = bundle;
    host.bundleByPID[@(app.pid)] = bundle;
    sceneLog("RuntimeSceneHost RuntimeBoard foreground pid=%d generation=%u state=%d\n",
             app.pid, app.generation, app.state);
    return YES;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        RuntimeSceneHost *host = [RuntimeSceneHost new];
        host.workspaces = [NSMutableDictionary dictionary];
        host.scenesByPID = [NSMutableDictionary dictionary];
        host.layersByPID = [NSMutableDictionary dictionary];
        host.dashboardScenesByPID = [NSMutableDictionary dictionary];
        host.clusterScenesByPID = [NSMutableDictionary dictionary];
        host.dashboardLayersByPID = [NSMutableDictionary dictionary];
        host.clusterLayersByPID = [NSMutableDictionary dictionary];
        host.bundleByPID = [NSMutableDictionary dictionary];
        if ((argc == 2 || argc == 3) && !strcmp(argv[1], "--probe")) {
            if (argc == 3 && !strcmp(argv[2], "--dismiss-bootui"))
                gDismissBootUI = YES;
            int result = [host connectDisplayWithMarker:YES];
            [host.context invalidate];
            sceneLog("RuntimeSceneHost display probe result=%d\n", result);
            return result ? 1 : 0;
        }
        BOOL workspace = argc == 2 && !strcmp(argv[1], "--native-workspace");
        BOOL shell = argc == 3 && !strcmp(argv[1], "--default-shell");
        BOOL initialize = shell || ((argc == 2 || argc == 3) && !strcmp(argv[1], "--initialize-workspace"));
        if (argc != 1 && !workspace && !initialize) {
            fprintf(stderr, "usage: %s [--probe | --native-workspace | --initialize-workspace [bundle-id] | --default-shell bundle-id]\n", argv[0]);
            return 2;
        }
        xpc_connection_t (*createNamed)(const char *, dispatch_queue_t, uint64_t) =
            dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
        pid_t (*peerPID)(xpc_connection_t) =
            dlsym(RTLD_DEFAULT, "xpc_connection_get_pid");
        if (!createNamed || !peerPID) {
            sceneLog("RuntimeSceneHost native XPC interface unavailable\n");
            return 1;
        }
        __attribute__((objc_precise_lifetime)) xpc_connection_t listener = createNamed(
            serviceName, dispatch_get_main_queue(), XPC_CONNECTION_MACH_SERVICE_LISTENER);
        if (!listener)
            return 1;
        xpc_connection_set_event_handler(listener, ^(xpc_object_t incoming) {
            if (xpc_get_type(incoming) != XPC_TYPE_CONNECTION) {
                const char *error = xpc_get_type(incoming) == XPC_TYPE_ERROR
                    ? xpc_dictionary_get_string(incoming, XPC_ERROR_KEY_DESCRIPTION) : NULL;
                sceneLog("RuntimeSceneHost listener event: %s\n", error ?: "unknown");
                return;
            }
            xpc_connection_t peer = (xpc_connection_t)incoming;
            xpc_connection_set_target_queue(peer, dispatch_get_main_queue());
            __block pid_t pid = 0;
            xpc_connection_set_event_handler(peer, ^(xpc_object_t message) {
                @autoreleasepool {
                    if (!pid && xpc_get_type(message) == XPC_TYPE_DICTIONARY)
                        pid = peerPID(peer);
                    handleMessage(host, peer, pid, message);
                }
            });
            xpc_connection_activate(peer);
        });
        xpc_connection_activate(listener);
        sceneLog("RuntimeSceneHost listening on %s\n", serviceName);
        __attribute__((objc_precise_lifetime)) id domain = nil;
        if (workspace)
            domain = startNativeWorkspace();
        if (shell && !configureDefaultShell(host, [NSString stringWithUTF8String:argv[2]]))
            return 1;
        if (initialize)
            domain = initializeNativeWorkspace(host);
        if (domain && initialize && argc == 3) {
            NSString *bundle = [NSString stringWithUTF8String:argv[2]];
            Class<SceneNamedWorkspace> cls =
                (Class<SceneNamedWorkspace>)NSClassFromString(@"FBSceneWorkspace");
            if (bundle.length && [cls respondsToSelector:@selector(workspaceWithIdentifier:)]) {
                host.sceneWorkspace = [cls workspaceWithIdentifier:bundle];
                if (host.sceneWorkspace) host.workspaces[bundle] = host.sceneWorkspace;
            }
            sceneLog("RuntimeSceneHost native scene workspace requested=%s actual=%s main=%d\n",
                     argv[2], host.sceneWorkspace.workspaceIdentifier.UTF8String ?: "(none)",
                     NSThread.isMainThread);
            if (!host.sceneWorkspace)
                return 1;
            host.sceneWorkspace.delegate = host;
            sceneLog("RuntimeSceneHost native workspace delegate installed main=%d\n", NSThread.isMainThread);
            if (shell) {
                id support = [NSClassFromString(@"UISApplicationSupportService") sharedInstance];
                id context = [NSClassFromString(@"UISApplicationInitializationContext") defaultContext];
                if (!support || !context)
                    return 1;
                Class<SceneProcessManager> managerClass = (Class)NSClassFromString(@"FBProcessManager");
                [[managerClass sharedInstance] addObserver:host];
                sceneLog("RuntimeSceneHost UIKit application support on %s\n", shellService);
                activateForegroundScene(host, host.owner, bundle);
            }
            CFRunLoopRun();
            return 0;
        }
        (void)domain;
        dispatch_main();
    }
}
