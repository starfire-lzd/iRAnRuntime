#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=$1
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -dynamiclib -fobjc-arc -O2 -Wall -Werror \
    -framework Foundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox \
    -install_name /usr/local/lib/libRuntimeVideo.dylib "$here/encoder.m" -o "$output"
codesign --force --sign - "$output"
