#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-carplay-app/libRuntimeCarPlayApp.dylib"}
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -dynamiclib -fno-objc-arc -fobjc-weak -O1 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
    -framework Foundation -framework UIKit -framework CarPlay -framework MapKit -framework CoreGraphics -framework QuartzCore \
    -install_name /usr/local/lib/libRuntimeCarPlayApp.dylib \
    "$here/main.m" "$here/vehicle-templates.m" "$here/vehicle-navigation.m" "$here/carplay.m" -o "$output"
codesign --force --sign - "$output"
