// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import "control.h"
#import "remote-alert.h"
#import "scene-layout.h"
#import "scene-lifecycle.h"
#import "scene-context.h"
#import "scene-workspace.h"
#import "../runtime-panel-input/foreground.h"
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
static BOOL gExternalDisplayConnected;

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
- (void)invalidate;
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
- (void)updateSettings:(id)settings withTransitionContext:(id)transition completion:(void (^)(void))completion;
- (id)settings;
- (id)clientSettings;
- (id)uiClientSettings;
- (BOOL)idleTimerDisabled;
- (void)addObserver:(id)observer;
- (id)layerManager;
- (id)scene;
- (void)removeObserver:(id)observer;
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
- (id)currentMode;
- (id)_copyWithOverrideSize:(CGSize)size scale:(CGFloat)scale;
- (id)copyWithOverrideMode:(id)mode;
- (id)copyWithUniqueIdentifier:(NSString *)identifier;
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
- (void)deactivateWithTransitionContext:(id)context;
- (void)invalidate;
- (NSString *)internalWorkspaceIdentifier;
+ (id)identityForInjectedEndpointToProcessIdentity:(id)identity;
@end

@protocol SceneTerminationRequest <NSObject>
+ (instancetype)requestForProcess:(id)process withLabel:(NSString *)label;
@property(nonatomic) NSUInteger options;
@end

@protocol SceneClientProcess <NSObject>
- (void)_terminateWithRequest:(id)request completion:(id)completion;
- (id)identity;
- (pid_t)pid;
@end

@interface CALayer (RuntimeSceneHostLayer)
@property(nonatomic) uint32_t contextId;
@property(nonatomic) BOOL hitTestsAsOpaque;
@end

@interface RuntimeSceneLayerGroup : CALayer
@property(nonatomic) uint32_t contextId;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, CALayer *> *contextLayers;
- (void)synchronizeLayers:(NSArray *)layers primaryContext:(uint32_t)context;
@end

@implementation RuntimeSceneLayerGroup
- (void)setContextId:(uint32_t)context {
    if (_contextId == context) return;
    _contextId = context;
    CALayer *layer = [NSClassFromString(@"CALayerHost") layer];
    layer.contextId = context;
    layer.hitTestsAsOpaque = NO;
    self.contextLayers = context ? [NSMutableDictionary dictionaryWithObject:layer forKey:@(context)] :
                                  [NSMutableDictionary dictionary];
    self.sublayers = context ? @[layer] : @[];
    [self setNeedsLayout];
}
- (void)synchronizeLayers:(NSArray *)layers primaryContext:(uint32_t)context {
    NSMutableDictionary *next = [NSMutableDictionary dictionary];
    NSMutableArray *ordered = [NSMutableArray array];
    for (id nativeLayer in layers) {
        NSNumber *key = @([nativeLayer contextID]);
        CALayer *layer = self.contextLayers[key];
        if (!layer) {
            layer = [NSClassFromString(@"CALayerHost") layer];
            layer.contextId = key.unsignedIntValue;
            layer.hitTestsAsOpaque = NO;
        }
        next[key] = layer;
        [ordered addObject:layer];
    }
    _contextId = context;
    self.contextLayers = next;
    self.sublayers = ordered;
    [self setNeedsLayout];
}
- (void)layoutSublayers {
    [super layoutSublayers];
    for (CALayer *layer in self.sublayers) layer.frame = self.bounds;
}
@end

static void synchronizeSceneLayers(CALayer *layer, id scene, NSMapTable *contentRenderIDs) {
    if (![layer isKindOfClass:RuntimeSceneLayerGroup.class] || !scene) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    uint32_t context = runtimeSceneContentContext(scene, layer.contextId, contentRenderIDs);
    [(RuntimeSceneLayerGroup *)layer synchronizeLayers:runtimeSceneContentLayers(scene) primaryContext:context];
    [CATransaction commit];
    [CATransaction flush];
}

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

@interface RuntimeDisplayScene : NSObject
@property(nonatomic, copy) NSString *displayIdentifier;
@property(nonatomic, copy) NSString *workspaceIdentifier;
@property(nonatomic, copy) NSString *sceneIdentifier;
@property(nonatomic, copy) NSString *bundle;
@property(nonatomic) RBRecord process;
@property(nonatomic) CGSize pixelSize;
@property(nonatomic, strong) id displayConfiguration;
@property(nonatomic, strong) id<SceneNamedWorkspace> workspace;
@property(nonatomic, strong) id scene;
@property(nonatomic, strong) CALayer *layer;
@property(nonatomic) BOOL visible;
@property(nonatomic, copy) void (^completion)(int);
@end
@implementation RuntimeDisplayScene
@end

@interface RuntimeSceneHost : NSObject <FBProcessManagerObserver>
- (void)releaseWindowForPID:(pid_t)peer selectFallback:(BOOL)selectFallback;
@property(nonatomic, strong) id<SceneContext> context;
@property(nonatomic, strong) CALayer *root;
@property(nonatomic, strong) CALayer *primaryRoot;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *resolvingTasks;
@property(nonatomic, copy) void (^pendingPresentation)(int);
@property(nonatomic) pid_t presentationPID;
@property(nonatomic) uint32_t presentationGeneration;
@property(nonatomic, strong) RuntimeDisplayScene *secondary;
@property(nonatomic, strong) RuntimeDisplayScene *pendingSecondary;
@property(nonatomic, strong) RuntimeDisplayScene *carplay;
@property(nonatomic, strong) RuntimeDisplayScene *pendingCarPlay;
@property(nonatomic) uint32_t secondaryGeneration;
@property(nonatomic, strong) CALayer *hostLayer;
@property(nonatomic, strong) id systemShellService;
@property(nonatomic, strong) id remoteAlertManager;
@property(nonatomic, strong) id<RuntimeLayoutPublishing> continuityPublisher;
@property(nonatomic, strong) id sensorMode;
@property(nonatomic) pid_t owner;
@property(nonatomic) pid_t desktopPID;
@property(nonatomic) RBRecord foregroundApp;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, strong) id<SceneWorkspaceEndpoint> workspaceEndpoint;
@property(nonatomic) uint32_t lastCommit;
@property(nonatomic, strong) id foregroundScene;
@property(nonatomic, strong) NSMapTable *contentRenderIDs;
@property(nonatomic, strong) NSMapTable<NSNumber *, id> *editingScenes;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id<SceneNamedWorkspace>> *workspaces;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *scenesByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *applicationScenesByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *generationsByPID;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *terminatingPIDs;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, CALayer *> *layersByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *dashboardScenesByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *clusterScenesByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, CALayer *> *dashboardLayersByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, CALayer *> *clusterLayersByPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *bundleByPID;
@end

static BOOL pendingDisplayScene(RuntimeSceneHost *host, RuntimeDisplayScene *slot) {
    return host.pendingSecondary == slot || host.pendingCarPlay == slot;
}

static RuntimeDisplayScene *displaySceneForBundle(RuntimeSceneHost *host, NSString *bundle) {
    for (RuntimeDisplayScene *slot in @[host.pendingSecondary ?: NSNull.null, host.secondary ?: NSNull.null,
                                       host.pendingCarPlay ?: NSNull.null, host.carplay ?: NSNull.null])
        if ((id)slot != NSNull.null && [slot.bundle isEqualToString:bundle]) return slot;
    return nil;
}

static void activateForegroundScene(RuntimeSceneHost *host, pid_t pid, NSString *identifier);
static void attachForegroundLayer(RuntimeSceneHost *host, pid_t pid, uint32_t generation, int attempt);
static void attachSecondaryScene(RuntimeSceneHost *host, RuntimeDisplayScene *slot, int attempt);
static void activateForegroundSceneWithCompletion(RuntimeSceneHost *host, pid_t pid, NSString *identifier, void (^completion)(int));
static void resolveLaunchedApp(RuntimeSceneHost *host, NSString *bundle, int attempt, void (^completion)(int));
static void releaseProcessScenes(RuntimeSceneHost *host, pid_t pid, uint32_t generation);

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
    Class<SceneNamedWorkspace> cls = (Class<SceneNamedWorkspace>)NSClassFromString(@"FBSceneWorkspace");
    if (![cls respondsToSelector:@selector(workspaceWithIdentifier:)]) return nil;
    id<SceneNamedWorkspace> workspace = runtimeGetWorkspace(host.workspaces, (Class)cls, bundle, host);
    return workspace;
}

static BOOL externalDisplay(void) {
    return gExternalDisplayConnected;
}

static NSString *mainSceneIdentifier(NSString *bundle, uint32_t generation) {
    return [NSString stringWithFormat:@"%@.main.%u", bundle, generation];
}

static void setApplicationScenesForeground(RuntimeSceneHost *host, pid_t pid, BOOL foreground) {
    runtimeSetSceneForeground(host.applicationScenesByPID[@(pid)], foreground);
    if (host.applicationScenesByPID[@(pid)] != host.scenesByPID[@(pid)])
        runtimeSetSceneForeground(host.scenesByPID[@(pid)], foreground);
    runtimeSetSceneForeground(host.dashboardScenesByPID[@(pid)], foreground);
    runtimeSetSceneForeground(host.clusterScenesByPID[@(pid)], foreground);
}

static BOOL scenePreventsSleep(id scene) {
    id settings = [scene respondsToSelector:@selector(uiClientSettings)] ?
        [scene uiClientSettings] : [scene clientSettings];
    return [settings respondsToSelector:@selector(idleTimerDisabled)] && [settings idleTimerDisabled];
}

static void updatePanelIdleTimer(RuntimeSceneHost *host) {
    setSceneIdleTimerDisabled(scenePreventsSleep(host.foregroundScene) ||
                              scenePreventsSleep(host.secondary.scene));
}

static void layoutDisplayScenes(RuntimeSceneHost *host) {
    updatePanelIdleTimer(host);
    if (!host.primaryRoot || !host.root) return;
    CGRect bounds = host.root.bounds;
    CGRect viewport = runtimePrimaryViewport(bounds, host.secondary != nil);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    host.primaryRoot.bounds = bounds;
    host.primaryRoot.anchorPoint = CGPointZero;
    host.primaryRoot.position = viewport.origin;
    host.primaryRoot.transform = CATransform3DMakeScale(viewport.size.width / bounds.size.width,
                                                      viewport.size.height / bounds.size.height, 1);
    if (host.secondary.layer) {
        CALayer *layer = host.secondary.layer;
        CGRect target = runtimeSecondaryViewport(bounds);
        layer.anchorPoint = CGPointZero;
        layer.position = target.origin;
        layer.transform = CATransform3DMakeScale(target.size.width / layer.bounds.size.width,
                                               target.size.height / layer.bounds.size.height, 1);
    }
    [CATransaction commit];
    [CATransaction flush];
}

static void destroyDisplayScene(RuntimeSceneHost *host, RuntimeDisplayScene *slot, int result) {
    if (!slot) return;
    [slot.scene removeObserver:host];
    [[slot.scene layerManager] removeObserver:host];
    runtimeSetSceneForeground(slot.scene, NO);
    runtimeDisconnectScene(slot.scene);
    [slot.scene invalidate];
    [slot.layer removeFromSuperlayer];
    if (slot.visible) {
        RBRecord record = slot.process;
        rb_call(RB_HIDDEN, &record, MACH_PORT_NULL);
        slot.visible = NO;
    }
    if (slot.workspaceIdentifier) runtimeInvalidateWorkspace(host.workspaces, slot.workspaceIdentifier);
    slot.scene = nil;
    slot.layer = nil;
    slot.workspace = nil;
    if (slot.completion) {
        void (^complete)(int) = slot.completion;
        slot.completion = nil;
        complete(result);
    }
}

static void finishPresentation(RuntimeSceneHost *host, int error) {
    void (^complete)(int) = host.pendingPresentation;
    if (!complete) return;
    host.pendingPresentation = nil;
    complete(error);
}

static void showLayerForPID(RuntimeSceneHost *host, pid_t pid) {
    if (host.desktopPID <= 0) {
        for (NSNumber *key in host.bundleByPID)
            if ([host.bundleByPID[key] isEqualToString:@"com.apple.CarPlayApp"]) {
                host.desktopPID = key.intValue;
                break;
            }
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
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
            [host.primaryRoot addSublayer:foregroundLayer];
        }
        host.hostLayer = foregroundLayer;
    } else {
        if (foregroundLayer) {
            foregroundLayer.hidden = NO;
            [host.primaryRoot addSublayer:foregroundLayer];
        }
        CALayer *desktopLayer = host.layersByPID[@(host.desktopPID)];
        if (externalDisplay() && desktopLayer && host.desktopPID != pid) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            CAShapeLayer *mask = [CAShapeLayer layer];
            mask.frame = desktopLayer.bounds;
            CGPathRef path = CGPathCreateWithRect(CGRectMake(0, 0, 64, desktopLayer.bounds.size.height), NULL);
            mask.path = path;
            CGPathRelease(path);
            desktopLayer.mask = mask;
            desktopLayer.hidden = NO;
            [host.primaryRoot addSublayer:desktopLayer];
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
            [host.primaryRoot addSublayer:clusterLayer];
            host.hostLayer = clusterLayer;
        }
    } else if ([[NSFileManager defaultManager] fileExistsAtPath:@"/private/var/tmp/runtime-show-dashboard"]) {
        for (NSNumber *key in host.layersByPID)
            host.layersByPID[key].hidden = YES;
        CALayer *dashboardLayer = host.dashboardLayersByPID[@(pid)];
        if (dashboardLayer) {
            dashboardLayer.hidden = NO;
            [host.primaryRoot addSublayer:dashboardLayer];
            host.hostLayer = dashboardLayer;
        }
    }
    NSString *bundle = host.bundleByPID[@(pid)] ?: @"";
    publishForeground(bundle);
    host.foregroundScene = host.scenesByPID[@(pid)];
    layoutDisplayScenes(host);
    [CATransaction commit];
    [CATransaction flush];
    sceneLog("RuntimeSceneHost switched foreground layer pid=%d layer=%d scene=%s\n",
             pid, host.hostLayer != nil, host.foregroundScene ? object_getClassName(host.foregroundScene) : "(nil)");
}

@implementation RuntimeSceneHost
- (void)scene:(id)scene didUpdateClientSettings:(id)update {
    (void)update;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (scene == self.foregroundScene || scene == self.secondary.scene)
            updatePanelIdleTimer(self);
    });
}

- (void)sceneLayerManagerDidUpdateLayers:(id)manager {
    dispatch_async(dispatch_get_main_queue(), ^{
        id scene = [manager scene];
        for (NSNumber *key in self.scenesByPID) {
            if (self.scenesByPID[key] != scene || key.intValue != self.owner) continue;
            uint32_t current = [self.layersByPID[key] contextId];
            uint32_t selected = runtimeSceneContentContext(scene, current, self.contentRenderIDs);
            for (id layer in [manager layers])
                sceneLog("RuntimeSceneHost foreground scene layer pid=%d class=%s renderID=%llu contextID=%u "
                         "level=%.3f keyboard=%d proxy=%d current=%u selected=%u currentSelected=%d\n",
                         key.intValue, class_getName(object_getClass(layer)),
                         (unsigned long long)[layer renderID], [layer contextID], [(NSObject *)layer level],
                         [layer isKeyboardLayer], [layer isKeyboardProxyLayer], current, selected,
                         [layer contextID] == selected);
            if (selected != current)
                attachForegroundLayer(self, key.intValue, self.foregroundApp.generation, 0);
            synchronizeSceneLayers(self.layersByPID[key], scene, self.contentRenderIDs);
            break;
        }
        for (NSNumber *key in self.dashboardScenesByPID)
            if (self.dashboardScenesByPID[key] == scene)
                synchronizeSceneLayers(self.dashboardLayersByPID[key], scene, self.contentRenderIDs);
        for (NSNumber *key in self.clusterScenesByPID)
            if (self.clusterScenesByPID[key] == scene)
                synchronizeSceneLayers(self.clusterLayersByPID[key], scene, self.contentRenderIDs);
        RuntimeDisplayScene *slot = self.pendingSecondary.scene == scene ? self.pendingSecondary :
            self.secondary.scene == scene ? self.secondary :
            self.pendingCarPlay.scene == scene ? self.pendingCarPlay :
            self.carplay.scene == scene ? self.carplay : nil;
        if (!slot) return;
        if (pendingDisplayScene(self, slot)) {
            attachSecondaryScene(self, slot, 0);
            return;
        }
        uint32_t context = runtimeSceneContentContext(scene, slot.layer.contextId, self.contentRenderIDs);
        if (slot.layer) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            BOOL changed = runtimeBindSceneContext(slot.layer, context);
            synchronizeSceneLayers(slot.layer, scene, self.contentRenderIDs);
            [CATransaction commit];
            [CATransaction flush];
            if (changed) sceneLog("RuntimeSceneHost secondary refreshed pid=%d context=%u\n", slot.process.pid, context);
        }
    });
}
- (void)processManager:(id)manager didAddProcess:(id<SceneClientProcess>)process {
    pid_t pid = process.pid;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (pid == self.owner) {
            sceneLog("RuntimeSceneHost native foreground process registered pid=%d\n", pid);
            activateForegroundScene(self, pid, self.bundleIdentifier);
        }
    });
}

- (void)processManager:(id)manager didRemoveProcess:(id<SceneClientProcess>)process {
    pid_t pid = process.pid;
    dispatch_async(dispatch_get_main_queue(), ^{
        RBRecord current = {.role = RB_APP, .pid = pid};
        int error = rb_call(RB_QUERY, &current, MACH_PORT_NULL);
        if (!error && current.state != RB_EXITED) return;
        uint32_t generation = error ? self.generationsByPID[@(pid)].unsignedIntValue : current.generation;
        if (!generation) {
            for (RuntimeDisplayScene *slot in @[self.secondary ?: NSNull.null, self.pendingSecondary ?: NSNull.null,
                                               self.carplay ?: NSNull.null, self.pendingCarPlay ?: NSNull.null])
                if ((id)slot != NSNull.null && slot.process.pid == pid) {
                    generation = slot.process.generation;
                    break;
                }
        }
        if (generation) releaseProcessScenes(self, pid, generation);
    });
}

- (void)workspace:(id<SceneNamedWorkspace>)workspace didReceiveSceneRequestWithOptions:(id)options
       fromProcess:(id<SceneClientProcess>)process completion:(void (^)(id, NSError *))completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        pid_t caller = [process respondsToSelector:@selector(pid)] ? [process pid] : 0;
        sceneLog("RuntimeSceneHost native workspace delegate pid=%d workspace=%s main=%d\n",
                 caller, workspace.workspaceIdentifier.UTF8String, NSThread.isMainThread);
        int error = ENOTSUP;
        id scene = nil;
        RuntimeDisplayScene *slot = self.pendingSecondary.workspace == workspace ? self.pendingSecondary :
            self.secondary.workspace == workspace ? self.secondary :
            self.pendingCarPlay.workspace == workspace ? self.pendingCarPlay :
            self.carplay.workspace == workspace ? self.carplay : nil;
        NSString *expectedBundle = slot.bundle ?: workspace.workspaceIdentifier;
        NSString *callerBundle = caller > 0 ? self.bundleByPID[@(caller)] : nil;
        id callerIdentity = [process respondsToSelector:@selector(identity)] ? [process identity] : nil;
        if (!callerBundle && workspace && self.workspaces[workspace.workspaceIdentifier] == workspace)
            callerBundle = IOSIdentityBundle(callerIdentity, expectedBundle);
        sceneLog("RuntimeSceneHost workspace caller pid=%d bundle=%s identity=%s\n", caller,
                 callerBundle.UTF8String ?: "(nil)",
                 [[callerIdentity description] UTF8String] ?: "(nil)");
        if (!NSThread.isMainThread || !workspace || self.workspaces[workspace.workspaceIdentifier] != workspace) {
            error = EINVAL;
        } else if (caller <= 0 || !callerBundle || ![callerBundle isEqualToString:expectedBundle]) {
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
                RBRecord requester = {.role = RB_APP, .pid = caller};
                int lookup = rb_call(RB_QUERY, &requester, MACH_PORT_NULL);
                if (lookup) {
                    if (completion) completion(nil, [NSError errorWithDomain:NSPOSIXErrorDomain code:lookup userInfo:nil]);
                    return;
                }
                id identity = [identityClass identityForIdentifier:slot.sceneIdentifier ?: mainSceneIdentifier(callerBundle, requester.generation)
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
    RuntimeDisplayScene *secondary = displaySceneForBundle(self, bundle);
    if (secondary && [secondary.bundle isEqualToString:bundle] && self.owner != peer) {
        xpc_dictionary_set_bool(reply, "foreground", true);
        xpc_dictionary_set_bool(reply, "accepted", false);
        xpc_dictionary_set_int64(reply, "error", ENOTSUP);
        xpc_dictionary_set_string(reply, "scene-id", secondary.sceneIdentifier.UTF8String);
        xpc_dictionary_set_uint64(reply, "display-id", nativeDisplay().displayId);
        xpc_dictionary_set_double(reply, "width", secondary.pixelSize.width);
        xpc_dictionary_set_double(reply, "height", secondary.pixelSize.height);
        return;
    }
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
                if (self.owner != peer) setApplicationScenesForeground(self, self.owner, NO);
                error = rb_call(RB_ACQUIRE, &app, MACH_PORT_NULL);
                if (error) {
                    setApplicationScenesForeground(self, self.owner, YES);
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
                NSString *sceneIdentifier = mainSceneIdentifier(bundle, app.generation);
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
    self.primaryRoot = [CALayer layer];
    self.primaryRoot.frame = self.root.bounds;
    self.primaryRoot.contentsScale = pointScale;
    [self.root addSublayer:self.primaryRoot];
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
    if (existingLayer && existingLayer.contextId != child) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        runtimeBindSceneContext(existingLayer, child);
        [CATransaction commit];
        [CATransaction flush];
        sceneLog("RuntimeSceneHost rebound layer pid=%d context=%u\n", peer, child);
    }
    BOOL preview = [[NSFileManager defaultManager] fileExistsAtPath:
        cluster ? @"/private/var/tmp/runtime-show-cluster" : @"/private/var/tmp/runtime-show-dashboard"];
    Class hostClass = NSClassFromString(@"CALayerHost");
    if (![hostClass isSubclassOfClass:CALayer.class] ||
        ![hostClass instancesRespondToSelector:@selector(setContextId:)])
        return ENOTSUP;
    if (!existingLayer) {
        CALayer *layer = [RuntimeSceneLayerGroup layer];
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
        [self.primaryRoot addSublayer:layer];
        self.context.layer = self.root;
        [CATransaction commit];
        [CATransaction flush];
    } else {
        existingLayer.hidden = !preview;
        if (preview)
            [self.primaryRoot addSublayer:existingLayer];
    }
    synchronizeSceneLayers(map[@(peer)], cluster ? self.clusterScenesByPID[@(peer)] :
                           self.dashboardScenesByPID[@(peer)], self.contentRenderIDs);
    if (preview) {
        for (NSNumber *key in self.layersByPID)
            self.layersByPID[key].hidden = YES;
        CALayer *layer = map[@(peer)];
        layer.hidden = NO;
        [self.primaryRoot addSublayer:layer];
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
    if (existingLayer && existingLayer.contextId != child) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        runtimeBindSceneContext(existingLayer, child);
        [CATransaction commit];
        [CATransaction flush];
        sceneLog("RuntimeSceneHost rebound layer pid=%d context=%u\n", peer, child);
    }
    if (self.lastCommit && commit < self.lastCommit)
        return EINVAL;

    Class hostClass = NSClassFromString(@"CALayerHost");
    if (![hostClass isSubclassOfClass:CALayer.class] ||
        ![hostClass instancesRespondToSelector:@selector(setContextId:)]) {
        sceneLog("RuntimeSceneHost native CALayerHost unavailable\n");
        return ENOTSUP;
    }

    if (!existingLayer) {
        CALayer *layer = [RuntimeSceneLayerGroup layer];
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
        [self.primaryRoot addSublayer:layer];
        self.context.layer = self.root;
        [CATransaction commit];
        [CATransaction flush];
        self.hostLayer = layer;
    }
    if (peer == self.owner)
        showLayerForPID(self, peer);
    if (!self.sensorMode) {
        id mode = [NSClassFromString(@"BKSHIDUISensorMode") buildModeForReason:@"RuntimeSceneHost foreground display" builder:^(id value) {
            [value setDigitizerEnabled:YES];
            [value setProximityDetectionMode:0];
        }];
        self.sensorMode = [[NSClassFromString(@"BKSHIDUISensorService") sharedInstance] requestUISensorMode:mode];
        sceneLog("RuntimeSceneHost requested sensor %s assertion=%s\n", [[mode description] UTF8String], [[self.sensorMode description] UTF8String]);
    }
    id activeScene = self.scenesByPID[@(peer)] ?: self.foregroundScene;
    synchronizeSceneLayers(self.layersByPID[@(peer)], activeScene, self.contentRenderIDs);
    [activeScene ui_setHitTestsAsOpaque:YES];
    self.lastCommit = commit;
    uint32_t parentCommit = self.context.commitId;
    BOOL acknowledged = parentCommit &&
        [self.context waitForCommitId:parentCommit timeout:0.25];
    BOOL rendering = [self.context waitForRenderingWithTimeout:0.25];
    sceneLog(
            "RuntimeSceneHost native attach pid=%d child=%u child-commit=%u parent=%u parent-commit=%u acknowledged=%d rendered=%d\n",
            peer, child, commit, self.context.contextId, parentCommit, acknowledged, rendering);
    if (acknowledged && rendering && self.owner == peer && self.presentationPID == peer &&
        self.presentationGeneration == self.foregroundApp.generation && self.hostLayer == self.layersByPID[@(peer)] &&
        !self.hostLayer.hidden && self.hostLayer.contextId == child)
        finishPresentation(self, 0);
    return acknowledged && rendering ? 0 : ETIMEDOUT;
}

- (void)releaseWindowForPID:(pid_t)peer {
    [self releaseWindowForPID:peer selectFallback:YES];
}

- (void)releaseWindowForPID:(pid_t)peer selectFallback:(BOOL)selectFallback {
    if (self.presentationPID == peer) finishPresentation(self, ESRCH);
    setApplicationScenesForeground(self, peer, NO);
    for (id scene in [NSSet setWithArray:@[self.applicationScenesByPID[@(peer)] ?: NSNull.null,
                       self.scenesByPID[@(peer)] ?: NSNull.null,
                       self.dashboardScenesByPID[@(peer)] ?: NSNull.null,
                       self.clusterScenesByPID[@(peer)] ?: NSNull.null]])
        if (scene != NSNull.null) {
            [scene removeObserver:self];
            [[scene layerManager] removeObserver:self];
            runtimeDisconnectScene(scene);
            [scene invalidate];
        }
    CALayer *layer = self.layersByPID[@(peer)];
    if (layer) {
        [layer removeFromSuperlayer];
        [self.layersByPID removeObjectForKey:@(peer)];
    }
    [self.scenesByPID removeObjectForKey:@(peer)];
    [self.applicationScenesByPID removeObjectForKey:@(peer)];
    [self.generationsByPID removeObjectForKey:@(peer)];
    [self.terminatingPIDs removeObject:@(peer)];
    [self.dashboardScenesByPID removeObjectForKey:@(peer)];
    [self.clusterScenesByPID removeObjectForKey:@(peer)];
    CALayer *dashLayer = self.dashboardLayersByPID[@(peer)];
    if (dashLayer) { [dashLayer removeFromSuperlayer]; [self.dashboardLayersByPID removeObjectForKey:@(peer)]; }
    CALayer *clusterLayer = self.clusterLayersByPID[@(peer)];
    if (clusterLayer) { [clusterLayer removeFromSuperlayer]; [self.clusterLayersByPID removeObjectForKey:@(peer)]; }
    if (self.secondary.process.pid != peer && self.pendingSecondary.process.pid != peer &&
        self.carplay.process.pid != peer && self.pendingCarPlay.process.pid != peer)
        [self.bundleByPID removeObjectForKey:@(peer)];
    if (self.owner != peer)
        return;
    RBRecord app = self.foregroundApp;
    if (app.pid == peer) {
        int result = rb_call(RB_RELEASE, &app, MACH_PORT_NULL);
        sceneLog("RuntimeSceneHost RuntimeBoard release pid=%d result=%d\n", peer, result);
    }
    pid_t fallback = 0;
    if (selectFallback) for (NSNumber *key in self.layersByPID) {
        if (key.intValue != peer) { fallback = key.intValue; break; }
    }
    self.owner = fallback;
    self.bundleIdentifier = fallback ? self.bundleByPID[@(fallback)] : nil;
    self.foregroundApp = (RBRecord){0};
    self.foregroundScene = nil;
    updatePanelIdleTimer(self);
    self.lastCommit = 0;
    if (fallback) {
        setApplicationScenesForeground(self, fallback, YES);
        showLayerForPID(self, fallback);
        RBRecord next = {.role = RB_APP, .pid = fallback};
        if (!rb_call(RB_QUERY, &next, MACH_PORT_NULL))
            rb_call(RB_ACQUIRE, &next, MACH_PORT_NULL);
        self.foregroundApp = next;
        return;
    }
    if (self.secondary || self.pendingSecondary || self.layersByPID.count) {
        showLayerForPID(self, 0);
        return;
    }
    [self.context invalidate];
    self.context = nil;
    self.primaryRoot = nil;
    self.root = nil;
    self.hostLayer = nil;
}

@end

static void attachForegroundLayer(RuntimeSceneHost *host, pid_t pid, uint32_t generation, int attempt);

static void attachForegroundLayer(RuntimeSceneHost *host, pid_t pid, uint32_t generation, int attempt) {
    if ([host.terminatingPIDs containsObject:@(pid)] || host.owner != pid || host.foregroundApp.generation != generation)
        return;
    id activeScene = host.scenesByPID[@(pid)];
    uint32_t context = runtimeSceneContentContext(activeScene, [host.layersByPID[@(pid)] contextId], host.contentRenderIDs);
    if (context) {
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
    [scene addObserver:host];
    [[scene layerManager] addObserver:host];
    if (cluster) host.clusterScenesByPID[@(pid)] = scene;
    else host.dashboardScenesByPID[@(pid)] = scene;
    sceneLog("RuntimeSceneHost %s scene stored bundle=%s pid=%d role=%s\n",
             cluster ? "cluster" : "dashboard", bundle.UTF8String, pid, roleName.UTF8String);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if ([host.terminatingPIDs containsObject:@(pid)] || host.owner != pid || host.foregroundApp.generation != generation)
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
    if ([host.terminatingPIDs containsObject:@(pid)] || host.owner != pid || host.foregroundApp.generation != generation)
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

static void resolveLaunchedApp(RuntimeSceneHost *host, NSString *bundle, int attempt, void (^completion)(int)) {
    if (!attempt) {
        completion = [completion copy];
        host.resolvingTasks[bundle] = completion;
    }
    if (attempt >= 100) {
        [host.resolvingTasks removeObjectForKey:bundle];
        sceneLog("RuntimeSceneHost launched app resolution timeout bundle=%s\n", bundle.UTF8String);
        completion(ETIMEDOUT);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (host.resolvingTasks[bundle] != completion) { completion(ECANCELED); return; }
        RBRecord alt = {.role = RB_APP};
        snprintf(alt.bundle, sizeof alt.bundle, "%s", bundle.UTF8String);
        int error = rb_call(RB_QUERY, &alt, MACH_PORT_NULL);
        if (attempt == 0 || attempt == 10 || attempt == 50 || attempt == 99)
            sceneLog("RuntimeSceneHost app query attempt=%d error=%d pid=%d\n", attempt, error, alt.pid);
        if (error || !alt.pid) {
            resolveLaunchedApp(host, bundle, attempt + 1, completion);
            return;
        }
        Class<SceneProcessManager> cls = (Class)NSClassFromString(@"FBProcessManager");
        id<SceneClientProcess> process = [[cls sharedInstance] processForPID:alt.pid];
        sceneLog("RuntimeSceneHost launched app resolved bundle=%s pid=%d generation=%u native-process=%d attempt=%d\n",
                 bundle.UTF8String, alt.pid, alt.generation, process != nil, attempt);
        if (!process) {
            resolveLaunchedApp(host, bundle, attempt + 1, completion);
            return;
        }
        pid_t oldOwner = host.owner;
        if (oldOwner != alt.pid) setApplicationScenesForeground(host, oldOwner, NO);
        int acquire = rb_call(RB_ACQUIRE, &alt, MACH_PORT_NULL);
        sceneLog("RuntimeSceneHost alternate foreground pid=%d bundle=%s acquire=%d\n",
                 alt.pid, bundle.UTF8String, acquire);
        if (acquire) {
            setApplicationScenesForeground(host, oldOwner, YES);
            resolveLaunchedApp(host, bundle, attempt + 1, completion);
            return;
        }
        [host.resolvingTasks removeObjectForKey:bundle];
        RBRecord previous = host.foregroundApp;
        pid_t previousOwner = host.owner;
        NSString *previousBundle = host.bundleIdentifier;
        host.bundleByPID[@(alt.pid)] = bundle;
        workspaceForBundle(host, bundle);
        host.foregroundApp = alt;
        host.owner = alt.pid;
        if (previousOwner != alt.pid) host.lastCommit = 0;
        host.bundleIdentifier = bundle;
        finishPresentation(host, ECANCELED);
        void (^activated)(int) = ^(int result) {
            if (result && host.owner == alt.pid && host.foregroundApp.generation == alt.generation) {
                RBRecord release = alt;
                rb_call(RB_RELEASE, &release, MACH_PORT_NULL);
                RBRecord restore = previous;
                if (restore.pid) rb_call(RB_ACQUIRE, &restore, MACH_PORT_NULL);
                host.owner = previousOwner;
                host.bundleIdentifier = previousBundle;
                host.foregroundApp = previous;
                setApplicationScenesForeground(host, previousOwner, YES);
                if (previousOwner) showLayerForPID(host, previousOwner);
            }
            if (!result) recordRecentApplication(bundle);
            completion(result);
        };
        // A new process can be foreground before UIKit publishes a content context.
        // Complete the phone launch only after the matching scene has rendered.
        BOOL waitForLayer = !externalDisplay();
        if (waitForLayer) {
            host.presentationPID = alt.pid;
            host.presentationGeneration = alt.generation;
            host.pendingPresentation = activated;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (host.pendingPresentation == activated) finishPresentation(host, ETIMEDOUT);
            });
        }
        if (host.layersByPID[@(alt.pid)]) {
            setApplicationScenesForeground(host, alt.pid, YES);
            attachForegroundLayer(host, alt.pid, alt.generation, 0);
            if (!waitForLayer) activated(0);
        } else activateForegroundSceneWithCompletion(host, alt.pid, bundle, ^(int result) {
            if (!waitForLayer) activated(result);
            else if (result && host.pendingPresentation == activated) finishPresentation(host, result);
        });
    });
}

static void activateForegroundScene(RuntimeSceneHost *host, pid_t pid, NSString *identifier) {
    activateForegroundSceneWithCompletion(host, pid, identifier, nil);
}

static void activateForegroundSceneWithCompletion(RuntimeSceneHost *host, pid_t pid, NSString *identifier,
                                                  void (^completion)(int)) {
    uint32_t generation = host.foregroundApp.generation;
    dispatch_block_t activate = ^{
        Class<SceneProcessManager> cls = (Class)NSClassFromString(@"FBProcessManager");
        id<SceneClientProcess> process = [[cls sharedInstance] processForPID:pid];
        if (!process || [host.terminatingPIDs containsObject:@(pid)] || host.owner != pid || host.foregroundApp.generation != generation || host.scenesByPID[@(pid)]) {
            sceneLog("RuntimeSceneHost activation skipped pid=%d native-process=%d existing-scene=%d\n",
                     pid, process != nil, host.scenesByPID[@(pid)] != nil);
            BOOL existing = process && host.owner == pid &&
                host.foregroundApp.generation == generation && host.scenesByPID[@(pid)];
            if (existing) {
                setApplicationScenesForeground(host, pid, YES);
                attachForegroundLayer(host, pid, generation, 0);
            }
            if (completion) completion(existing ? 0 : ESRCH);
            return;
        }
        NSString *bundle = host.bundleByPID[@(pid)] ?: identifier;
        id<SceneNamedWorkspace> workspace = workspaceForBundle(host, bundle);
        if (!workspace) { if (completion) completion(ENOENT); return; }
        id client = [NSClassFromString(@"FBSSceneClientIdentity") identityForInjectedEndpointToProcessIdentity:process.identity];
        NSString *sceneIdentifier = mainSceneIdentifier(bundle, generation);
        id identity = [NSClassFromString(@"FBSSceneIdentity") identityForIdentifier:sceneIdentifier workspaceIdentifier:bundle];
        id definition = [NSClassFromString(@"FBSSceneDefinition") definition];
        [definition setIdentity:identity];
        [definition setClientIdentity:client];
        [definition setSpecification:[NSClassFromString(@"UIApplicationSceneSpecification") specification]];
        sceneLog("RuntimeSceneHost creating scene %s\n", [definition description].UTF8String);
        id scene = [workspace createSceneWithDefinition:definition];
        sceneLog("RuntimeSceneHost created scene %s internal=%s\n", [scene description].UTF8String, [identity internalWorkspaceIdentifier].UTF8String);
        if (!scene) { if (completion) completion(EIO); return; }
        id<SceneDisplay> display = nativeDisplay();
        id<SceneDisplayConfiguration> config = gDisplayConfiguration ?: [[NSClassFromString(@"FBSDisplayConfiguration") alloc] initWithCADisplay:display];
        CGFloat scale = [config pointScale];
        sceneLog("RuntimeSceneHost scene display configuration pointScale=%.2f bounds=%.0fx%.0f\n",
                 scale, display.bounds.size.width, display.bounds.size.height);
        if (scale <= 0) { if (completion) completion(EINVAL); return; }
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
        host.applicationScenesByPID[@(pid)] = scene;
        [scene addObserver:host];
        [[scene layerManager] addObserver:host];
        host.generationsByPID[@(pid)] = @(generation);
        sceneLog("RuntimeSceneHost app bundle=%s pid=%d scene stored\n", bundle.UTF8String, pid);

        [scene activateWithTransitionContext:nil];
        if (completion) completion(0);
        // External workspaces supply their own scene definitions and endpoints.
        if (!externalDisplay() ||
            access("/usr/local/lib/libRuntimeCarPlayDesktop.dylib", F_OK) != 0) {
            attachForegroundLayer(host, pid, generation, 0);
        } else if ([bundle isEqualToString:@"com.apple.CarPlayApp"]) {
            attachForegroundLayer(host, pid, generation, 0);
        } else if (templateSceneSpecificationClass()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (!externalDisplay() || [host.terminatingPIDs containsObject:@(pid)] || host.owner != pid || host.foregroundApp.generation != generation ||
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
                [carScene addObserver:host];
                [[carScene layerManager] addObserver:host];
                sceneLog("RuntimeSceneHost CarPlay scene stored bundle=%s pid=%d\n", bundle.UTF8String, pid);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_MSEC),
                               dispatch_get_main_queue(), ^{
                    if (!externalDisplay() || [host.terminatingPIDs containsObject:@(pid)] || host.owner != pid || host.foregroundApp.generation != generation ||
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

        sceneLog("RuntimeSceneHost native activation requested pid=%d generation=%u scene=%s\n",
                 pid, generation, sceneIdentifier.UTF8String);
    };
    dispatch_async(dispatch_get_main_queue(), activate);
}

static int launchRegisteredApplication(NSString *bundle) {
    RBRecord record = {.role = RB_APP};
    snprintf(record.bundle, sizeof record.bundle, "%s", bundle.UTF8String);
    int error = rb_call(RB_CAN_LAUNCH, &record, MACH_PORT_NULL);
    if (error) return error;
    size_t size = sizeof(mach_msg_header_t) + strlen(record.bundle) + 1;
    mach_msg_header_t *header = calloc(1, size);
    if (!header) return ENOMEM;
    header->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    header->msgh_remote_port = bootstrap_port;
    header->msgh_size = (mach_msg_size_t)size;
    header->msgh_id = RB_LAUNCH_APP;
    memcpy(header + 1, record.bundle, strlen(record.bundle) + 1);
    kern_return_t result = mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, header->msgh_size,
                                    0, MACH_PORT_NULL, 1000, MACH_PORT_NULL);
    free(header);
    return result == KERN_SUCCESS ? 0 : EIO;
}

static void releaseProcessScenes(RuntimeSceneHost *host, pid_t pid, uint32_t generation) {
    BOOL mainMatches = host.generationsByPID[@(pid)].unsignedIntValue == generation ||
        (host.foregroundApp.pid == pid && host.foregroundApp.generation == generation);
    BOOL secondaryMatches = host.secondary.process.pid == pid && host.secondary.process.generation == generation;
    BOOL pendingMatches = host.pendingSecondary.process.pid == pid && host.pendingSecondary.process.generation == generation;
    if (host.carplay.process.pid == pid && host.carplay.process.generation == generation) {
        RuntimeDisplayScene *active = host.carplay;
        host.carplay = nil;
        destroyDisplayScene(host, active, ESRCH);
    }
    if (host.pendingCarPlay.process.pid == pid && host.pendingCarPlay.process.generation == generation) {
        RuntimeDisplayScene *pending = host.pendingCarPlay;
        host.pendingCarPlay = nil;
        destroyDisplayScene(host, pending, ESRCH);
    }
    sceneLog("RuntimeSceneHost process exited pid=%d generation=%u primary=%d secondary=%d pending=%d\n",
             pid, generation, mainMatches, secondaryMatches, pendingMatches);
    {
        if (secondaryMatches) {
            RuntimeDisplayScene *active = host.secondary;
            host.secondary = nil;
            destroyDisplayScene(host, active, ESRCH);
        }
        if (pendingMatches) {
            RuntimeDisplayScene *pending = host.pendingSecondary;
            host.pendingSecondary = nil;
            destroyDisplayScene(host, pending, ESRCH);
        }
        if (mainMatches) [host releaseWindowForPID:pid];
        layoutDisplayScenes(host);
    }
}

static void failSecondaryScene(RuntimeSceneHost *host, RuntimeDisplayScene *slot, int error) {
    if (!pendingDisplayScene(host, slot)) return;
    if (host.pendingCarPlay == slot) host.pendingCarPlay = nil;
    else host.pendingSecondary = nil;
    destroyDisplayScene(host, slot, error);
}

static void attachSecondaryScene(RuntimeSceneHost *host, RuntimeDisplayScene *slot, int attempt) {
    if (!pendingDisplayScene(host, slot)) return;
    RBRecord current = slot.process;
    int error = rb_call(RB_QUERY, &current, MACH_PORT_NULL);
    if (error || current.generation != slot.process.generation) {
        failSecondaryScene(host, slot, error ?: ESRCH);
        return;
    }
    uint32_t contextID = runtimeSceneContentContext(slot.scene, 0, host.contentRenderIDs);
    if (!contextID) {
        if (slot == host.pendingCarPlay) {
            // A receiver may join after device services start. The layer observer delivers its first frame.
            if (slot.completion) {
                void (^complete)(int) = slot.completion;
                slot.completion = nil;
                sceneLog("RuntimeSceneHost external workspace active pid=%d awaiting content\n", current.pid);
                complete(0);
            }
            return;
        }
        if (attempt >= 60) { failSecondaryScene(host, slot, ETIMEDOUT); return; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            attachSecondaryScene(host, slot, attempt + 1);
        });
        return;
    }
    BOOL carplay = [slot.displayIdentifier isEqualToString:@"runtime.carplay"];
    if (!carplay && !host.context) {
        error = [host connectDisplay];
        if (error) { failSecondaryScene(host, slot, error); return; }
    }
    CGFloat scale = [(id<SceneDisplayConfiguration>)slot.displayConfiguration pointScale];
    CALayer *layer = [RuntimeSceneLayerGroup layer];
    if (!layer) { failSecondaryScene(host, slot, ENOTSUP); return; }
    layer.bounds = CGRectMake(0, 0, slot.pixelSize.width / scale, slot.pixelSize.height / scale);
    layer.contextId = contextID;
    synchronizeSceneLayers(layer, slot.scene, host.contentRenderIDs);
    layer.hitTestsAsOpaque = NO;
    slot.layer = layer;
    RuntimeDisplayScene *previous;
    if (carplay) {
        previous = host.carplay;
        host.carplay = slot;
        host.pendingCarPlay = nil;
    } else {
        previous = host.secondary;
        host.secondary = slot;
        host.pendingSecondary = nil;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [host.root addSublayer:layer];
        host.context.layer = host.root;
        layoutDisplayScenes(host);
        [CATransaction commit];
        [CATransaction flush];
    }
    destroyDisplayScene(host, previous, 0);
    sceneLog("RuntimeSceneHost secondary attached display=%s workspace=%s scene=%s pid=%d generation=%u size=%.0fx%.0f context=%u\n",
             slot.displayIdentifier.UTF8String, slot.workspaceIdentifier.UTF8String,
             slot.sceneIdentifier.UTF8String, slot.process.pid, slot.process.generation,
             slot.pixelSize.width, slot.pixelSize.height, contextID);
    if (slot.completion) {
        void (^complete)(int) = slot.completion;
        slot.completion = nil;
        complete(0);
    }
}

static void resolveSecondaryScene(RuntimeSceneHost *host, RuntimeDisplayScene *slot, int attempt) {
    if (!pendingDisplayScene(host, slot)) return;
    RBRecord record = {.role = RB_APP};
    snprintf(record.bundle, sizeof record.bundle, "%s", slot.bundle.UTF8String);
    int error = rb_call(RB_QUERY, &record, MACH_PORT_NULL);
    Class<SceneProcessManager> manager = (Class)NSClassFromString(@"FBProcessManager");
    id<SceneClientProcess> process = error ? nil : [[manager sharedInstance] processForPID:record.pid];
    if (!process) {
        if (attempt >= 100) { failSecondaryScene(host, slot, error ?: ETIMEDOUT); return; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            resolveSecondaryScene(host, slot, attempt + 1);
        });
        return;
    }
    slot.process = record;
    error = rb_call(RB_VISIBLE, &record, MACH_PORT_NULL);
    if (error) { failSecondaryScene(host, slot, error); return; }
    slot.visible = YES;
    host.bundleByPID[@(record.pid)] = slot.bundle;
    id configuration = gDisplayConfiguration ?: [[NSClassFromString(@"FBSDisplayConfiguration") alloc] initWithCADisplay:nativeDisplay()];
    CGFloat scale = [(id<SceneDisplayConfiguration>)configuration pointScale];
    if (scale <= 0) { failSecondaryScene(host, slot, EINVAL); return; }
    CGSize logicalSize = CGSizeMake(slot.pixelSize.width / scale, slot.pixelSize.height / scale);
    id mode = [[configuration currentMode] _copyWithOverrideSize:logicalSize scale:scale];
    id namedDisplay = [configuration copyWithUniqueIdentifier:slot.displayIdentifier];
    slot.displayConfiguration = [namedDisplay copyWithOverrideMode:mode];
    if (!slot.displayConfiguration) { failSecondaryScene(host, slot, ENODEV); return; }
    Class<SceneNamedWorkspace> workspaceClass = (Class)NSClassFromString(@"FBSceneWorkspace");
    slot.workspace = runtimeGetWorkspace(host.workspaces, (Class)workspaceClass, slot.workspaceIdentifier, host);
    if (!slot.workspace) { failSecondaryScene(host, slot, ENOENT); return; }
    id client = [NSClassFromString(@"FBSSceneClientIdentity") identityForInjectedEndpointToProcessIdentity:process.identity];
    id identity = [NSClassFromString(@"FBSSceneIdentity") identityForIdentifier:slot.sceneIdentifier
                                                                 workspaceIdentifier:slot.workspaceIdentifier];
    id definition = [NSClassFromString(@"FBSSceneDefinition") definition];
    [definition setIdentity:identity];
    [definition setClientIdentity:client];
    [definition setSpecification:[NSClassFromString(@"UIApplicationSceneSpecification") specification]];
    slot.scene = [slot.workspace createSceneWithDefinition:definition];
    if (!slot.scene) { failSecondaryScene(host, slot, EIO); return; }
    [slot.scene configureParameters:^(id parameters) {
        [parameters setDisplay:slot.displayConfiguration];
        [parameters updateSettingsWithBlock:^(id settings) {
            [settings setFrame:(CGRect){CGPointZero, logicalSize}];
            [settings setInterfaceOrientation:1];
            [settings setForeground:YES];
            [settings setOccluded:NO];
        }];
    }];
    [slot.scene addObserver:host];
    [[slot.scene layerManager] addObserver:host];
    [slot.scene ui_setHitTestsAsOpaque:YES];
    [slot.scene activateWithTransitionContext:nil];
    attachSecondaryScene(host, slot, 0);
}

static void setSecondaryDisplay(RuntimeSceneHost *host, NSString *request, void (^completion)(int)) {
    NSArray<NSString *> *fields = [request componentsSeparatedByString:@","];
    NSString *bundle = fields.count == 3 ? fields[2] : request.length ? nil : @"";
    if (!bundle) { completion(EINVAL); return; }
    if (!bundle.length) {
        RuntimeDisplayScene *pending = host.pendingSecondary;
        RuntimeDisplayScene *active = host.secondary;
        host.pendingSecondary = nil;
        host.secondary = nil;
        destroyDisplayScene(host, pending, ECANCELED);
        destroyDisplayScene(host, active, 0);
        layoutDisplayScenes(host);
        completion(0);
        return;
    }
    NSInteger width = fields[0].integerValue, height = fields[1].integerValue;
    if (width <= 0 || height <= 0 || width > 8192 || height > 8192 ||
        strlen(bundle.UTF8String) >= sizeof(((RBRecord *)0)->bundle)) {
        completion(EINVAL);
        return;
    }
    RuntimeDisplayScene *previous = host.pendingSecondary;
    host.pendingSecondary = nil;
    destroyDisplayScene(host, previous, ECANCELED);
    RuntimeDisplayScene *active = host.secondary;
    if ([active.bundle isEqualToString:bundle]) {
        CGSize pixels = CGSizeMake(width, height);
        if (!CGSizeEqualToSize(active.pixelSize, pixels)) {
            CGFloat scale = [(id<SceneDisplayConfiguration>)active.displayConfiguration pointScale];
            CGRect frame = CGRectMake(0, 0, width / scale, height / scale);
            [active.scene updateSettingsWithBlock:^(id settings) { [settings setFrame:frame]; }];
            active.pixelSize = pixels;
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            active.layer.bounds = frame;
            layoutDisplayScenes(host);
            [CATransaction commit];
            [CATransaction flush];
        }
        completion(0);
        return;
    }
    RuntimeDisplayScene *slot = [RuntimeDisplayScene new];
    slot.bundle = bundle;
    slot.displayIdentifier = @"runtime.secondary";
    slot.workspaceIdentifier = [NSString stringWithFormat:@"%@.runtime.secondary.%u", bundle, ++host.secondaryGeneration];
    slot.sceneIdentifier = [slot.workspaceIdentifier stringByAppendingString:@".scene"];
    slot.pixelSize = CGSizeMake(width, height);
    slot.completion = completion;
    host.pendingSecondary = slot;
    RBRecord record = {.role = RB_APP};
    snprintf(record.bundle, sizeof record.bundle, "%s", bundle.UTF8String);
    int error = rb_call(RB_QUERY, &record, MACH_PORT_NULL);
    if (error) error = launchRegisteredApplication(bundle);
    if (error) { failSecondaryScene(host, slot, error); return; }
    resolveSecondaryScene(host, slot, 0);
}

static void startCarPlayDesktop(RuntimeSceneHost *host, void (^completion)(int)) {
    if (host.carplay) { completion(0); return; }
    if (host.pendingCarPlay) {
        void (^previous)(int) = host.pendingCarPlay.completion;
        if (!previous) { completion(0); return; }
        host.pendingCarPlay.completion = ^(int error) {
            if (previous) previous(error);
            completion(error);
        };
        return;
    }
    RuntimeDisplayScene *slot = [RuntimeDisplayScene new];
    slot.bundle = @"com.apple.CarPlayApp";
    slot.displayIdentifier = @"runtime.carplay";
    slot.workspaceIdentifier = [NSString stringWithFormat:@"%@.runtime.carplay.%u", slot.bundle, ++host.secondaryGeneration];
    slot.sceneIdentifier = [slot.workspaceIdentifier stringByAppendingString:@".scene"];
    slot.pixelSize = nativeDisplay().bounds.size;
    slot.completion = completion;
    host.pendingCarPlay = slot;
    RBRecord record = {.role = RB_APP};
    snprintf(record.bundle, sizeof record.bundle, "%s", slot.bundle.UTF8String);
    int error = rb_call(RB_QUERY, &record, MACH_PORT_NULL);
    if (error) error = launchRegisteredApplication(slot.bundle);
    if (error) { failSecondaryScene(host, slot, error); return; }
    resolveSecondaryScene(host, slot, 0);
}

static void disconnectCarPlayScenes(RuntimeSceneHost *host) {
    RuntimeDisplayScene *pending = host.pendingCarPlay, *active = host.carplay;
    host.pendingCarPlay = nil;
    host.carplay = nil;
    destroyDisplayScene(host, pending, ECANCELED);
    destroyDisplayScene(host, active, 0);
    for (NSNumber *key in [host.scenesByPID.allKeys copy]) {
        id application = host.applicationScenesByPID[key];
        id current = host.scenesByPID[key];
        if (application && current != application) {
            [current removeObserver:host];
            [[current layerManager] removeObserver:host];
            runtimeSetSceneForeground(current, NO);
            runtimeDisconnectScene(current);
            [current invalidate];
            host.scenesByPID[key] = application;
        }
    }
    NSArray *sceneMaps = @[host.dashboardScenesByPID, host.clusterScenesByPID];
    NSArray *layerMaps = @[host.dashboardLayersByPID, host.clusterLayersByPID];
    for (NSMutableDictionary *map in sceneMaps) {
        for (id scene in map.allValues) {
            [scene removeObserver:host];
            [[scene layerManager] removeObserver:host];
            runtimeSetSceneForeground(scene, NO);
            runtimeDisconnectScene(scene);
            [scene invalidate];
        }
        [map removeAllObjects];
    }
    for (NSMutableDictionary *map in layerMaps) {
        for (CALayer *layer in map.allValues) [layer removeFromSuperlayer];
        [map removeAllObjects];
    }
    if (host.owner) {
        setApplicationScenesForeground(host, host.owner, YES);
        attachForegroundLayer(host, host.owner, host.foregroundApp.generation, 0);
    }
}

static void requestGracefulTermination(pid_t pid, uint32_t generation) {
    RBRecord current = {.role = RB_APP, .pid = pid};
    if (rb_call(RB_QUERY, &current, MACH_PORT_NULL) || current.generation != generation ||
            current.state != RB_TERMINATING) return;
    Class<SceneProcessManager> manager = (Class)NSClassFromString(@"FBProcessManager");
    id<SceneClientProcess> process = [[manager sharedInstance] processForPID:pid];
    Class<SceneTerminationRequest> cls = (Class)NSClassFromString(@"FBSProcessTerminationRequest");
    if (!process || !cls) {
        sceneLog("RuntimeSceneHost termination unavailable pid=%d generation=%u\n", pid, generation);
        return;
    }
    id<SceneTerminationRequest> request = [cls requestForProcess:process withLabel:@"Application exit"];
    request.options = 1; // FrontBoard graceful termination
    sceneLog("RuntimeSceneHost graceful termination pid=%d generation=%u\n", pid, generation);
    [process _terminateWithRequest:request completion:nil];
}

static void performApplicationOperation(RuntimeSceneHost *host, NSString *op, NSString *bundle,
                                         void (^completion)(int)) {
    if ([op isEqualToString:@"device-state"]) {
        if (![bundle isEqualToString:@"0"] && ![bundle isEqualToString:@"1"]) { completion(EINVAL); return; }
        BOOL connected = [bundle isEqualToString:@"1"];
        RBRecord record = {.role = RB_HOST, .state = connected};
        int error = rb_call(RB_DEVICE, &record, MACH_PORT_NULL);
        if (!error) {
            gExternalDisplayConnected = connected;
            sceneLog("RuntimeSceneHost device connected=%d owner=%d\n", connected, host.owner);
            if (connected) {
                startCarPlayDesktop(host, ^(int result) {
                    if (result && gExternalDisplayConnected) {
                        RBRecord disconnected = {.role = RB_HOST, .state = 0};
                        int rollback = rb_call(RB_DEVICE, &disconnected, MACH_PORT_NULL);
                        sceneLog("RuntimeSceneHost desktop failed=%d disconnect=%d\n", result, rollback);
                        gExternalDisplayConnected = NO;
                        disconnectCarPlayScenes(host);
                    }
                    completion(result);
                });
                return;
            }
            disconnectCarPlayScenes(host);
        }
        completion(error);
        return;
    }
    if ([op isEqualToString:@"shutdown"]) {
        for (NSNumber *key in host.scenesByPID) {
            [host.terminatingPIDs addObject:key];
            setApplicationScenesForeground(host, key.intValue, NO);
        }
        runtimeSetSceneForeground(host.secondary.scene, NO);
        runtimeSetSceneForeground(host.carplay.scene, NO);
        RuntimeDisplayScene *pendingCarPlay = host.pendingCarPlay;
        host.pendingCarPlay = nil;
        destroyDisplayScene(host, pendingCarPlay, ECANCELED);
        RuntimeDisplayScene *pending = host.pendingSecondary;
        host.pendingSecondary = nil;
        destroyDisplayScene(host, pending, ECANCELED);
        RBRecord record = {.role = RB_HOST};
        int error = rb_call(RB_SHUTDOWN, &record, MACH_PORT_NULL);
        sceneLog("RuntimeSceneHost shutdown result=%d\n", error);
        completion(error);
        return;
    }
    if ([op isEqualToString:@"process-exited"]) {
        NSArray<NSString *> *fields = [bundle componentsSeparatedByString:@","];
        if (fields.count != 2) { completion(EINVAL); return; }
        pid_t pid = (pid_t)fields[0].intValue;
        uint32_t generation = (uint32_t)fields[1].longLongValue;
        if (pid <= 0 || !generation) { completion(EINVAL); return; }
        releaseProcessScenes(host, pid, generation);
        completion(0);
        return;
    }
    if ([op isEqualToString:@"remove-task"]) {
        if (externalDisplay()) { completion(ENOTSUP); return; }
        [host.resolvingTasks removeObjectForKey:bundle];
        NSNumber *target = [host.bundleIdentifier isEqualToString:bundle] ? @(host.owner) : nil;
        for (NSNumber *key in host.generationsByPID) {
            if ([host.bundleByPID[key] isEqualToString:bundle]) {
                target = key;
                break;
            }
        }
        if (target && ![host.terminatingPIDs containsObject:target])
            [host releaseWindowForPID:target.intValue selectFallback:NO];
        completion(0);
        return;
    }
    if ([op isEqualToString:@"close-primary"]) {
        if (!host.secondary || externalDisplay()) { completion(ENOTSUP); return; }
        if (!host.owner || ![host.bundleIdentifier isEqualToString:bundle]) { completion(ESTALE); return; }
        if ([host.terminatingPIDs containsObject:@(host.owner)]) { completion(EBUSY); return; }
        [host releaseWindowForPID:host.owner selectFallback:NO];
        completion(0);
        return;
    }
    if ([op isEqualToString:@"set-secondary"]) {
        setSecondaryDisplay(host, bundle ?: @"", completion);
        return;
    }
    const char *identifier = bundle.UTF8String;
    if (!bundle.length || strlen(identifier) >= RB_LAUNCH_PAYLOAD_MAX) {
        completion(EINVAL);
        return;
    }
    RBRecord record = {.role = RB_APP};
    snprintf(record.bundle, sizeof record.bundle, "%s", identifier);
    if ([op isEqualToString:@"terminate-app"]) {
        int error = rb_call(RB_QUERY, &record, MACH_PORT_NULL);
        if (!error) {
            [host.terminatingPIDs addObject:@(record.pid)];
            setApplicationScenesForeground(host, record.pid, NO);
            if (host.pendingSecondary.process.pid == record.pid) {
                RuntimeDisplayScene *pending = host.pendingSecondary;
                host.pendingSecondary = nil;
                destroyDisplayScene(host, pending, ECANCELED);
            }
            RuntimeDisplayScene *secondary = host.secondary.process.pid == record.pid ? host.secondary : nil;
            RuntimeDisplayScene *carplay = host.carplay.process.pid == record.pid ? host.carplay : nil;
            runtimeSetSceneForeground(secondary.scene, NO);
            runtimeSetSceneForeground(carplay.scene, NO);
            error = rb_call(RB_TERMINATE, &record, MACH_PORT_NULL);
            if (error) {
                [host.terminatingPIDs removeObject:@(record.pid)];
                if (host.owner == record.pid) setApplicationScenesForeground(host, record.pid, YES);
                runtimeSetSceneForeground(secondary.scene, YES);
                runtimeSetSceneForeground(carplay.scene, YES);
            } else if (secondary) {
                host.secondary = nil;
                destroyDisplayScene(host, secondary, 0);
                layoutDisplayScenes(host);
            }
            if (!error && carplay) {
                host.carplay = nil;
                destroyDisplayScene(host, carplay, 0);
            }
        }
        completion(error);
        return;
    }
    if (![op isEqualToString:@"launch-app"]) {
        completion(EINVAL);
        return;
    }
    int error = rb_call(RB_CAN_LAUNCH, &record, MACH_PORT_NULL);
    if (error) {
        completion(error);
        return;
    }
    if (!rb_call(RB_QUERY, &record, MACH_PORT_NULL)) {
        resolveLaunchedApp(host, bundle, 0, completion);
        return;
    }
    if (!workspaceForBundle(host, bundle)) {
        completion(ENOENT);
        return;
    }
    size_t size = sizeof(mach_msg_header_t) + strlen(identifier) + 1;
    mach_msg_header_t *header = calloc(1, size);
    if (!header) {
        completion(ENOMEM);
        return;
    }
    header->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    header->msgh_remote_port = bootstrap_port;
    header->msgh_size = (mach_msg_size_t)size;
    header->msgh_id = RB_LAUNCH_APP;
    memcpy(header + 1, identifier, strlen(identifier) + 1);
    kern_return_t kr = mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, header->msgh_size,
                                0, MACH_PORT_NULL, 1000, MACH_PORT_NULL);
    free(header);
    if (kr != KERN_SUCCESS) {
        completion(EIO);
        return;
    }
    resolveLaunchedApp(host, bundle, 0, completion);
}

static BOOL isCurrentInputScene(RuntimeSceneHost *host, id scene, BOOL secondary) {
    pid_t pid = secondary ? host.secondary.process.pid : host.owner;
    return pid > 0 && ![host.terminatingPIDs containsObject:@(pid)] && [scene isActive] &&
        scene == (secondary ? host.secondary.scene : host.scenesByPID[@(pid)]);
}

static void handleMessage(RuntimeSceneHost *host, xpc_connection_t peer,
                          pid_t pid, xpc_object_t message) {
    if (xpc_get_type(message) != XPC_TYPE_DICTIONARY)
        return;
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    const char *op = xpc_dictionary_get_string(message, "op");
    if (op && !strcmp(op, "input-ready")) {
        NSDictionary *editing = host.editingScenes.dictionaryRepresentation;
        [host.editingScenes removeAllObjects];
        for (NSNumber *display in editing) {
            id scene = editing[display];
            BOOL secondary = display.boolValue;
            if (!isCurrentInputScene(host, scene, secondary)) continue;
            // UIKit reconnects the first responder on foreground entry. Keep the FBScene alive.
            sceneLog("RuntimeSceneHost renew input peer=%d display=%u\n", pid, display.unsignedIntValue);
            id settings = [[scene settings] mutableCopy];
            [settings setForeground:NO];
            [scene updateSettings:settings withTransitionContext:nil completion:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (isCurrentInputScene(host, scene, secondary)) runtimeSetSceneForeground(scene, YES);
                });
            }];
        }
        return;
    }
    if (op && !strcmp(op, "input-blur")) {
        [host.editingScenes removeObjectForKey:@(xpc_dictionary_get_uint64(message, "display"))];
        return;
    }
    if (op && (!strcmp(op, "input-target") || !strcmp(op, "input-focus"))) {
        if (!peer) return;
        pid_t target = (pid_t)xpc_dictionary_get_uint64(message, "pid");
        uint32_t generation = (uint32_t)xpc_dictionary_get_uint64(message, "generation");
        const char *identifier = xpc_dictionary_get_string(message, "scene-id");
        NSString *scene = identifier ? @(identifier) : nil;
        BOOL secondary = [scene isEqualToString:host.secondary.sceneIdentifier];
        RBRecord process = secondary ? host.secondary.process : host.foregroundApp;
        BOOL allowed = target > 0 && process.pid == target && process.generation == generation &&
            ![host.terminatingPIDs containsObject:@(target)] &&
            (secondary || (host.owner == target &&
             [scene isEqualToString:mainSceneIdentifier(host.bundleByPID[@(target)], generation)]));
        if (!strcmp(op, "input-focus")) {
            id editing = secondary ? host.secondary.scene : host.scenesByPID[@(target)];
            if (editing && allowed) [host.editingScenes setObject:editing forKey:@(secondary)];
            return;
        }
        if (!reply) return;
        xpc_dictionary_set_bool(reply, "allowed", allowed);
        xpc_dictionary_set_uint64(reply, "display", secondary ? 1 : 0);
        xpc_connection_send_message(peer, reply);
        return;
    }
    if (op && (!strcmp(op, "launch-app") || !strcmp(op, "terminate-app"))) {
        const char *bundle = xpc_dictionary_get_string(message, "bundle-id");
        NSString *identifier = bundle ? [NSString stringWithUTF8String:bundle] : nil;
        performApplicationOperation(host, @(op), identifier, ^(int error) {
            if (peer && reply) {
                xpc_dictionary_set_bool(reply, "accepted", error == 0);
                xpc_dictionary_set_int64(reply, "error", error);
                xpc_connection_send_message(peer, reply);
            }
        });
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
            if (!error) {
                if (host.owner != target) setApplicationScenesForeground(host, host.owner, NO);
                error = rb_call(RB_ACQUIRE, &record, MACH_PORT_NULL);
                if (error) setApplicationScenesForeground(host, host.owner, YES);
            }
            if (!error) {
                host.owner = target;
                host.bundleIdentifier = identifier;
                host.foregroundApp = record;
                recordRecentApplication(identifier);
                setApplicationScenesForeground(host, target, YES);
                attachForegroundLayer(host, target, record.generation, 0);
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
        RuntimeDisplayScene *secondary = displaySceneForBundle(host, identifier);
        if (!secondary || ![secondary.bundle isEqualToString:identifier] || host.owner == pid)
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
    if (!configureDisplayScale()) return nil;
    setenv("XPC_SERVICE_NAME", serviceName, 1);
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

@interface NSObject (RuntimeKeyboard)
+ (id)mainQueue;
- (instancetype)initWithLink:(id)link queue:(id)queue;
@end

static BOOL configureSystemShell(void) {
    // FrontBoard's native workspace and UIKit application support share this BoardServices domain.
    NSDictionary *domains = @{@"com.apple.frontboard": @{
        @"MachName": @(shellService),
        @"Start": @"Automatic",
        @"Multiplexing": @"Default",
        @"Services": @{
            @"com.apple.UIKit.KeyboardManagement.hosted": @{},
            @"com.apple.frontboard.workspace-service": @{
                @"Options": @{
                    @"RegisterWorkspaces": @[@"com.apple.InputUI.keyboard"],
                    @"ReconnectShmemIdentifier": @"RuntimeSceneHost"
                }
            },
            @"com.apple.frontboard.layout-monitor": @{},
            @"com.apple.frontboard.system-service": @{},
            @"com.apple.uis.applicationSupportService": @{},
            @"com.apple.springboard.remote-alert-service": @{}
        }
    }};
    NSData *data = [NSJSONSerialization dataWithJSONObject:domains
                           options:0 error:NULL];
    NSString *configuration = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!configuration || setenv("BSServiceDomains", configuration.UTF8String, 1))
        return NO;

    return YES;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        RuntimeSceneHost *host = [RuntimeSceneHost new];
        host.workspaces = [NSMutableDictionary dictionary];
        host.scenesByPID = [NSMutableDictionary dictionary];
        host.applicationScenesByPID = [NSMutableDictionary dictionary];
        host.generationsByPID = [NSMutableDictionary dictionary];
        host.resolvingTasks = [NSMutableDictionary dictionary];
        host.terminatingPIDs = [NSMutableSet set];
        host.contentRenderIDs = [NSMapTable weakToStrongObjectsMapTable];
        host.editingScenes = [NSMapTable strongToWeakObjectsMapTable];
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
        if (argc != 1) {
            fprintf(stderr, "usage: %s [--probe [--dismiss-bootui]]\n", argv[0]);
            return 2;
        }
        if (!configureSystemShell()) return 1;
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
        __block BOOL ready = NO;
        NSMutableArray<dispatch_block_t> *pendingOperations = [NSMutableArray array];
        startSceneControl(^(NSString *op, NSString *identifier, void (^complete)(int)) {
            dispatch_block_t operation = ^{ performApplicationOperation(host, op, identifier, complete); };
            if (ready) operation();
            else [pendingOperations addObject:operation];
        }, ^(pid_t pid, uint32_t generation) {
            requestGracefulTermination(pid, generation);
        });
        __attribute__((objc_precise_lifetime)) id domain = initializeNativeWorkspace(host);
        if (!domain) return 1;
        host.remoteAlertManager = runtime_remote_alert_start();
        if (!host.remoteAlertManager) {
            sceneLog("RuntimeSceneHost remote alert server unavailable\n");
            return 1;
        }
        dlopen("/System/Library/PrivateFrameworks/KeyboardArbiter.framework/KeyboardArbiter", RTLD_NOW);
        // UIKit owns the keyboard workspace and pairs it with the application scene.
        id keyboardWorkspace = [NSClassFromString(@"_UIKeyboardInputSceneWorkspace") sharedInstance];
        id queue = [NSClassFromString(@"BSServiceDispatchQueue") mainQueue];
        __attribute__((objc_precise_lifetime)) id arbiter = [[NSClassFromString(@"_UIKeyboardArbiter") alloc] initWithLink:nil queue:queue];
        [arbiter resume];
        sceneLog("RuntimeSceneHost keyboard arbiter=%s workspace=%s\n",
                 object_getClassName(arbiter), object_getClassName(keyboardWorkspace));
        id support = [NSClassFromString(@"UISApplicationSupportService") sharedInstance];
        id context = [NSClassFromString(@"UISApplicationInitializationContext") defaultContext];
        if (!support || !context) return 1;
        Class<SceneProcessManager> managerClass = (Class)NSClassFromString(@"FBProcessManager");
        [[managerClass sharedInstance] addObserver:host];
        ready = YES;
        sceneLog("RuntimeSceneHost ready owner=%d control=runtime-control.sock\n", host.owner);
        for (dispatch_block_t operation in [pendingOperations copy]) operation();
        [pendingOperations removeAllObjects];
        CFRunLoopRun();
        return 0;
    }
}
