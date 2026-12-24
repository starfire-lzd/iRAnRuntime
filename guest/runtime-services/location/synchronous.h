// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
int runtime_location_sync_start(void);
void runtime_location_sync_stop(void);
@class NSData, NSDate;
void runtime_location_sync_update(NSData *record, NSDate *timestamp);
