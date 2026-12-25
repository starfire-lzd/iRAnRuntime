// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>

int runtime_sharing_start(BOOL (^available)(void));
void runtime_sharing_reset(void);
void runtime_sharing_stop(void);
