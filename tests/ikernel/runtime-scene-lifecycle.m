// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-scene-host/scene-lifecycle.h"
#import "../../guest/runtime-scene-host/scene-layout.h"
#import "../../guest/runtime-scene-host/scene-context.h"
#import "../../guest/runtime-scene-host/scene-workspace.h"
#include <assert.h>

@interface TestScene : NSObject
@property(nonatomic) BOOL foreground;
@property(nonatomic, getter=isActive) BOOL active;
@property(nonatomic) BOOL occluded;
@property(nonatomic) unsigned activated;
@property(nonatomic) unsigned deactivated;
@property(nonatomic, strong) NSMutableArray<NSString *> *events;
@end
@implementation TestScene
- (instancetype)init { if ((self = [super init])) _events = [NSMutableArray array]; return self; }
- (void)configureParameters:(void (^)(id))block {
    assert(!self.active);
    block(self);
}
- (void)updateSettingsWithBlock:(void (^)(id))block { block(self); [self.events addObject:@"settings"]; }
- (void)activateWithTransitionContext:(id)context { (void)context; assert(!self.active); self.active = YES; self.activated++; [self.events addObject:@"activate"]; }
- (void)deactivateWithTransitionContext:(id)context { (void)context; assert(self.active); self.active = NO; self.deactivated++; [self.events addObject:@"deactivate"]; }
@end

@interface TestLayer : NSObject
@property(nonatomic) uint32_t contextId;
@property(nonatomic) uint64_t renderID;
@property(nonatomic) double level;
@property(nonatomic) BOOL keyboard;
@property(nonatomic) BOOL keyboardProxy;
@end
@implementation TestLayer
- (uint32_t)contextID { return self.contextId; }
- (BOOL)isKeyboardLayer { return self.keyboard; }
- (BOOL)isKeyboardProxyLayer { return self.keyboardProxy; }
@end
@interface TestLayerManager : NSObject
@property(nonatomic, copy) NSArray *layers;
@end
@implementation TestLayerManager
- (id)layerManager { return self; }
@end

static NSMutableDictionary *nativeWorkspaces;
static unsigned workspaceCreations;
@interface TestWorkspace : NSObject
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, weak) id delegate;
@end
@implementation TestWorkspace
+ (id)workspaceWithIdentifier:(NSString *)identifier {
    assert(!nativeWorkspaces[identifier]);
    TestWorkspace *workspace = [TestWorkspace new];
    workspace.identifier = identifier;
    nativeWorkspaces[identifier] = workspace;
    workspaceCreations++;
    return workspace;
}
- (void)invalidate { [nativeWorkspaces removeObjectForKey:self.identifier]; }
@end

int main(void) {
    @autoreleasepool {
        TestScene *primary = [TestScene new], *secondary = [TestScene new];
        runtimeSetSceneForeground(primary, YES);
        runtimeSetSceneForeground(secondary, YES);
        runtimeSetSceneForeground(primary, NO);
        assert(!primary.foreground && primary.occluded && primary.deactivated == 0);
        assert(secondary.foreground && !secondary.occluded && secondary.deactivated == 0);
        assert(([primary.events isEqual:@[@"settings", @"activate", @"settings"]]));
        runtimeSetSceneForeground(primary, YES);
        assert(primary.foreground && !primary.occluded && primary.activated == 1);
        runtimeSetSceneForeground(primary, YES);
        assert(primary.activated == 1);
        runtimeSetSceneForeground(primary, NO);
        runtimeSetSceneForeground(primary, NO);
        assert(primary.deactivated == 0);
        runtimeDisconnectScene(primary);
        runtimeDisconnectScene(primary);
        assert(primary.deactivated == 1);
        assert(secondary.deactivated == 0);
        runtimeSetSceneForeground(nil, NO);
        NSMapTable *contentRenderIDs = [NSMapTable weakToStrongObjectsMapTable];
        TestLayerManager *manager = [TestLayerManager new];
        TestLayer *keyboard = [TestLayer new], *old = [TestLayer new], *fresh = [TestLayer new], *host = [TestLayer new];
        keyboard.keyboard = YES; keyboard.contextId = 10;
        old.contextId = 20; old.renderID = 200;
        fresh.contextId = 30; fresh.renderID = 300;
        manager.layers = @[keyboard, old];
        assert(runtimeBindSceneContext(host, runtimeSceneContentContext(manager, host.contextId, contentRenderIDs)));
        assert(host.contextId == 20);
        manager.layers = @[keyboard, fresh, old];
        assert(runtimeSceneContentContext(manager, 0, contentRenderIDs) == 20);
        assert(runtimeSceneContentContext(manager, host.contextId, contentRenderIDs) == 20);
        manager.layers = @[keyboard, fresh];
        assert(runtimeBindSceneContext(host, runtimeSceneContentContext(manager, host.contextId, contentRenderIDs)));
        assert(host.contextId == 30);
        assert(!runtimeBindSceneContext(host, runtimeSceneContentContext(manager, host.contextId, contentRenderIDs)));
        manager.layers = @[keyboard];
        assert(!runtimeBindSceneContext(host, runtimeSceneContentContext(manager, host.contextId, contentRenderIDs)));
        assert(host.contextId == 30);
        TestLayer *resumed = [TestLayer new], *input = [TestLayer new];
        resumed.renderID = fresh.renderID; resumed.contextId = 31;
        input.renderID = 400; input.contextId = 40;
        manager.layers = @[keyboard, resumed, input];
        assert(runtimeBindSceneContext(host, runtimeSceneContentContext(manager, host.contextId, contentRenderIDs)));
        assert(host.contextId == 31);
        assert([[contentRenderIDs objectForKey:manager] unsignedLongLongValue] == 300);
        TestLayer *overlay = [TestLayer new], *proxy = [TestLayer new];
        overlay.contextId = 60; overlay.renderID = 600; overlay.level = 10;
        proxy.contextId = 70; proxy.renderID = 700; proxy.keyboardProxy = YES;
        // A transparent window requires its original window below it, including at equal levels.
        manager.layers = @[old, fresh, keyboard, proxy];
        assert(([runtimeSceneContentLayers(manager) isEqualToArray:@[old, fresh]]));
        manager.layers = @[overlay, old, fresh, keyboard, proxy];
        assert(([runtimeSceneContentLayers(manager) isEqualToArray:@[old, fresh, overlay]]));
        manager.layers = @[old, overlay];
        assert(([runtimeSceneContentLayers(manager) isEqualToArray:@[old, overlay]]));
        manager.layers = @[keyboard, proxy];
        assert(runtimeSceneContentLayers(manager).count == 0);
        manager.layers = @[resumed, old, overlay];
        assert(([runtimeSceneContentLayers(manager) isEqualToArray:@[resumed, old, overlay]]));
        manager.layers = @[keyboard];
        assert(runtimeSceneContentContext(manager, host.contextId, contentRenderIDs) == 0);
        assert(!runtimeBindSceneContext(host, runtimeSceneContentContext(manager, host.contextId, contentRenderIDs)));
        assert(host.contextId == 31);
        assert([[contentRenderIDs objectForKey:manager] unsignedLongLongValue] == 300);
        resumed.contextId = 32;
        manager.layers = @[keyboard, resumed, input];
        assert(runtimeBindSceneContext(host, runtimeSceneContentContext(manager, host.contextId, contentRenderIDs)));
        assert(host.contextId == 32);
        TestLayerManager *otherManager = [TestLayerManager new];
        TestLayer *otherContent = [TestLayer new], *otherHost = [TestLayer new];
        otherContent.renderID = 500; otherContent.contextId = 50;
        otherManager.layers = @[resumed, otherContent];
        assert(runtimeBindSceneContext(otherHost, runtimeSceneContentContext(otherManager, 0, contentRenderIDs)));
        assert(otherHost.contextId == 50);
        otherContent.contextId = 51;
        otherManager.layers = @[otherContent, resumed];
        assert(runtimeBindSceneContext(otherHost, runtimeSceneContentContext(otherManager, otherHost.contextId, contentRenderIDs)));
        assert(otherHost.contextId == 51);
        assert([[contentRenderIDs objectForKey:otherManager] unsignedLongLongValue] == 500);
        assert(runtimeSceneContentContext(manager, host.contextId, contentRenderIDs) == 32);
        assert(host.contextId == 32);
        assert([[contentRenderIDs objectForKey:manager] unsignedLongLongValue] == 300);
        nativeWorkspaces = [NSMutableDictionary dictionary];
        NSMutableDictionary *registry = [NSMutableDictionary dictionary];
        id firstWorkspace = runtimeGetWorkspace(registry, TestWorkspace.class, @"app", primary);
        assert(firstWorkspace == runtimeGetWorkspace(registry, TestWorkspace.class, @"app", primary));
        assert(workspaceCreations == 1);
        id secondaryWorkspace = runtimeGetWorkspace(registry, TestWorkspace.class, @"app.secondary", secondary);
        assert(secondaryWorkspace != firstWorkspace && workspaceCreations == 2);
        runtimeInvalidateWorkspace(registry, @"app.secondary");
        assert(!nativeWorkspaces[@"app.secondary"] && !registry[@"app.secondary"]);
        assert(runtimeGetWorkspace(registry, TestWorkspace.class, @"app.secondary", secondary) != secondaryWorkspace);
        assert(workspaceCreations == 3);
        assert(runtimeGetWorkspace(registry, TestWorkspace.class, @"app", primary) == firstWorkspace);
        assert(workspaceCreations == 3);
        CGRect lcd = CGRectMake(0, 0, 1170, 2532);
        CGRect left = runtimePrimaryViewport(lcd, true), right = runtimeSecondaryViewport(lcd);
        assert(CGRectEqualToRect(left, CGRectMake(0, 633, 585, 1266)));
        assert(CGRectEqualToRect(right, CGRectMake(585, 633, 585, 1266)));
        assert(!CGRectIntersectsRect(left, right));
        assert(CGRectEqualToRect(runtimePrimaryViewport(lcd, false), lcd));
        CGRect rotated = CGRectMake(0, 0, 2532, 1170);
        assert(CGRectEqualToRect(runtimePrimaryViewport(rotated, true), CGRectMake(0, 292.5, 1266, 585)));
    }
    return 0;
}
