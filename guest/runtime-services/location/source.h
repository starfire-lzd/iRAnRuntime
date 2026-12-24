// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>
#include <stdbool.h>

// The callback receives the hl-location JSON events (kind 1, 2 and 4).
// State events add connected; authorization remains the last actual host value.
// Start waits up to two seconds for the first state, then reconnects asynchronously.
int runtime_location_source_start(dispatch_queue_t callbacks, void (^event)(NSDictionary *));
void runtime_location_source_stop(void);
void runtime_location_source_update(bool location, bool heading, bool background);
void runtime_location_source_request_authorization(void);
// Before the first host state, authorization is absent rather than guessed.
NSDictionary *runtime_location_source_state(void);
