#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
output="${1:-$here/../../build/guest/runtime-render}"
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -fobjc-arc \
    -O2 -Wall -Wextra -Werror -framework Foundation -framework CoreGraphics -framework QuartzCore -framework IOSurface \
    "$here/main.m" -o "$output"
# 24B156 SecTask queries the DER entitlement blob via csops.
codesign --force --sign - --generate-entitlement-der \
    --entitlements "$here/../entitlements/runtime-displayable-context.plist" "$output"
codesign --verify --strict "$output"
