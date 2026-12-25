// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>

@protocol RuntimeRemoteAlertPresenter <NSObject>
- (void)activateRemoteAlert:(NSString *)identifier configuration:(NSDictionary *)configuration reply:(void (^)(BOOL shown, NSError *error))reply;
- (void)invalidateRemoteAlert:(NSString *)identifier;
@end

@protocol RuntimeRemoteAlertObserver <NSObject>
- (void)remoteAlertDidDismiss:(NSString *)identifier error:(NSError *)error;
@end

int runtime_prompt_alert_start(BOOL (^available)(void), void (^present)(uint32_t token), void (^dismiss)(uint32_t token));
void runtime_prompt_alert_stop(void);
void runtime_prompt_alert_ready(BOOL accepted, NSError *error);
void runtime_prompt_alert_shown(uint32_t token, BOOL shown);
void runtime_prompt_alert_dismissed(uint32_t token, NSError *error);
void runtime_prompt_alert_disconnect(void);
