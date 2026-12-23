#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-carplay-audio-probe/audiomxd"}
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O1 -Wall -Wextra -Werror "$here/main.c" -o "$output"
codesign --force --sign - "$output"
