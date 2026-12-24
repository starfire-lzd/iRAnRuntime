// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>

static inline CGRect runtimePrimaryViewport(CGRect bounds, bool secondary) {
    if (!secondary) return bounds;
    return CGRectMake(bounds.origin.x, bounds.origin.y + bounds.size.height * 0.25,
                      bounds.size.width * 0.5, bounds.size.height * 0.5);
}

static inline CGRect runtimeSecondaryViewport(CGRect bounds) {
    return CGRectMake(bounds.origin.x + bounds.size.width * 0.5,
                      bounds.origin.y + bounds.size.height * 0.25,
                      bounds.size.width * 0.5, bounds.size.height * 0.5);
}
