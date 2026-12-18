#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
output="${1:-$here/../../build/guest/runtime-manager}"
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -std=c17 \
    -O2 -Wall -Wextra -Werror "$here/main.c" "$here/running-board.c" -o "$output"
codesign --force --sign - "$output"
