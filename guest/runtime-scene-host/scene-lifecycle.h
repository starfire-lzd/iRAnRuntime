// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>

@interface NSObject (RuntimeSceneLifecycle)
- (void)configureParameters:(void (^)(id))block;
- (void)updateSettingsWithBlock:(void (^)(id))block;
- (void)setForeground:(BOOL)foreground;
- (void)setOccluded:(BOOL)occluded;
- (void)activateWithTransitionContext:(id)context;
- (BOOL)isActive;
- (void)deactivateWithTransitionContext:(id)context;
@end

static inline void runtimeSetSceneForeground(id scene, BOOL foreground) {
    if (!scene) return;
    BOOL active = [scene isActive];
    void (^update)(id) = ^(id settings) {
        [settings setForeground:foreground];
        [settings setOccluded:!foreground];
    };
    if (active) [scene updateSettingsWithBlock:update];
    else [scene configureParameters:^(id parameters) {
        [parameters updateSettingsWithBlock:update];
    }];
    if (foreground && !active) [scene activateWithTransitionContext:nil];
}

// FBScene deactivation disconnects UIKit and discards the live window hierarchy.
static inline void runtimeDisconnectScene(id scene) {
    if ([scene isActive]) [scene deactivateWithTransitionContext:nil];
}
