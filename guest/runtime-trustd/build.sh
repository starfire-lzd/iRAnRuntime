#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-trustd/runtime-trustd"}
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O2 -Wall -Wextra -Werror \
    -fblocks -framework Foundation "$here/main.m" -o "$output"
codesign --force --sign - "$output"
