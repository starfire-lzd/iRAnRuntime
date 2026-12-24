#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
output="${1:-$here/../../build/guest/runtime-manager}"
mkdir -p "$(dirname "$output")"
. "$here/../xpc/prepare.sh" "$output" "$here/../xpc"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -std=c17 -fblocks \
    -O2 -Wall -Wextra -Werror "$here/main.c" "$here/running-board.c" "$here/firmware.c" \
    "$here/catalog.m" "$xpc_library" -framework Foundation -framework CoreFoundation -o "$output"
codesign --force --sign - "$output"
