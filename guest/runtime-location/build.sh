#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-location/libRuntimeLocation.dylib"}
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -dynamiclib -O2 -Wall -Wextra \
    -Wno-unused-parameter -Wno-deprecated-declarations -Wno-objc-protocol-method-implementation -Werror -fblocks -framework Foundation -framework CoreLocation -framework CoreMotion -framework UIKit \
    -install_name /usr/local/lib/libRuntimeLocation.dylib "$here/bridge.m" "$here/motion.m" "$here/text-input.m" -o "$output"
codesign --force --sign - "$output"
