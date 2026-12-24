#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-carplay-touch/libRuntimeTouch.dylib"}
mkdir -p "$(dirname "$output")"
. "$here/../ipc/prepare.sh" "$output" "$here/../ipc"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -dynamiclib -fobjc-arc -O1 -Wall -Wextra -Werror \
    -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore \
    -install_name /usr/local/lib/libRuntimeTouch.dylib "$here/main.m" "$here/../../app/src/main/cpp/kernel/hostlink/protocol.c" "$ipc_library" -o "$output"
codesign --force --sign - "$output"
