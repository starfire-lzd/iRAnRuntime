// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>

@interface NSObject (RuntimeSceneContext)
- (id)layerManager;
- (NSArray *)layers;
- (BOOL)isKeyboardLayer;
- (BOOL)isKeyboardProxyLayer;
- (uint32_t)contextID;
- (uint32_t)contextId;
- (void)setContextId:(uint32_t)value;
@end

static inline uint32_t runtimeSceneContentContext(id scene, uint32_t current) {
    uint32_t content = 0;
    for (id layer in [[scene layerManager] layers]) {
        if ([layer isKeyboardLayer] || [layer isKeyboardProxyLayer]) continue;
        uint32_t context = [layer contextID];
        if (!context) continue;
        // A transient overlay may precede the still-live content layer.
        if (context == current) return current;
        content = context;
    }
    return content;
}

static inline BOOL runtimeBindSceneContext(id layer, uint32_t context) {
    if (!layer || !context || [layer contextId] == context) return NO;
    [layer setContextId:context];
    return YES;
}
