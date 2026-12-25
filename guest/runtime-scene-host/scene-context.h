// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>

@interface NSObject (RuntimeSceneContext)
- (id)layerManager;
- (NSArray *)layers;
- (BOOL)isKeyboardLayer;
- (BOOL)isKeyboardProxyLayer;
- (uint64_t)renderID;
- (double)level;
- (uint32_t)contextID;
- (uint32_t)contextId;
- (void)setContextId:(uint32_t)value;
@end

static inline NSArray *runtimeSceneContentLayers(id scene) {
    NSMutableArray *content = [NSMutableArray array];
    for (NSObject *layer in [[scene layerManager] layers]) {
        if ([layer isKeyboardLayer] || [layer isKeyboardProxyLayer] || ![layer contextID]) continue;
        NSUInteger index = 0;
        while (index < content.count && [(NSObject *)content[index] level] <= [layer level]) index++;
        [content insertObject:layer atIndex:index];
    }
    return content;
}

static inline uint32_t runtimeSceneContentContext(id scene, uint32_t current,
                                                  NSMapTable *contentRenderIDs) {
    uint64_t renderID = [[contentRenderIDs objectForKey:scene] unsignedLongLongValue];
    id content = nil;
    for (id layer in [[scene layerManager] layers]) {
        if ([layer isKeyboardLayer] || [layer isKeyboardProxyLayer] || ![layer contextID]) continue;
        // UIKit recreates contexts on resume but retains the content window's render ID.
        if (renderID && [layer renderID] == renderID) return [layer contextID];
        if (!content || [content contextID] != current) content = layer;
    }
    if (content) [contentRenderIDs setObject:@([content renderID]) forKey:scene];
    return [content contextID];
}

static inline BOOL runtimeBindSceneContext(id layer, uint32_t context) {
    if (!layer || !context || [layer contextId] == context) return NO;
    [layer setContextId:context];
    return YES;
}
