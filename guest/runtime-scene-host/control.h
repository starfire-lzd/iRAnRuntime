// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>

typedef void (^SceneOperation)(NSString *, NSString *, void (^)(int));
typedef void (^SceneTermination)(pid_t, uint32_t);
void startSceneControl(SceneOperation operation, SceneTermination terminate);
void setSceneIdleTimerDisabled(BOOL disabled);
