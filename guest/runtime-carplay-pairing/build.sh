#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-carplay-pairing/libRuntimeCarPlayPairing.dylib"}
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -dynamiclib -fobjc-arc -O1 -Wall -Wextra -Werror \
    -Wno-deprecated-declarations \
    -framework Foundation -framework Security \
    -install_name /usr/local/lib/libRuntimeCarPlayPairing.dylib "$here/main.m" -o "$output"
codesign --force --sign - "$output"
