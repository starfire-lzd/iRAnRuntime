// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <sys/types.h>
#include <stdbool.h>
#ifdef __OBJC__
@class NSDictionary;
@class NSString;
#define RUNTIME_HARDWARE_STATE_CHANGED @"RuntimeHardwareStateChanged"
void runtime_permissions_update(NSDictionary *state);
bool runtime_declares_usage(pid_t pid, NSString *key);
bool runtime_hardware_allowed(int operation, NSDictionary *state);
#endif
int runtime_permissions_start(void);
void runtime_permissions_stop(void);
