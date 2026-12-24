// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Events run on the source's reader thread; values remain valid for the callback.
// Kind 1 exposes motion/altimeter availability in values[0]/values[1].
// Kind 6 carries pressure in hPa and elapsed realtime in seconds.
int runtime_motion_source_start(void (*event)(int kind, const double *values));
void runtime_motion_source_update(bool motion, bool altimeter);
void runtime_motion_source_stop(void);
bool runtime_motion_authorized(void);

#ifdef __cplusplus
}
#endif
