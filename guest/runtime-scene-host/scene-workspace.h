// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>

@interface NSObject (RuntimeSceneWorkspace)
+ (id)workspaceWithIdentifier:(NSString *)identifier;
- (void)setDelegate:(id)delegate;
- (void)invalidate;
@end

static inline id runtimeGetWorkspace(NSMutableDictionary *registry, Class workspaceClass,
                                     NSString *identifier, id delegate) {
    id workspace = registry[identifier];
    if (!workspace) {
        workspace = [workspaceClass workspaceWithIdentifier:identifier];
        if (workspace) registry[identifier] = workspace;
    }
    [workspace setDelegate:delegate];
    return workspace;
}

static inline void runtimeInvalidateWorkspace(NSMutableDictionary *registry, NSString *identifier) {
    id workspace = registry[identifier];
    [workspace setDelegate:nil];
    [workspace invalidate];
    [registry removeObjectForKey:identifier];
}
