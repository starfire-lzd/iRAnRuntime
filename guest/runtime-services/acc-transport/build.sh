#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../../build/runtime-acc-transport/runtime-acc-transport"}
mkdir -p "$(dirname "$output")"
xcrun --sdk iphoneos clang -target arm64-apple-ios17.0 -fobjc-arc -O1 -Wall -Wextra -Werror \
    -framework Foundation -lpthread "$here/main.m" \
    "$here/../../../app/src/main/cpp/kernel/hostlink/protocol.c" -o "$output"
codesign --force --sign - \
    --entitlements "$here/runtime-acc-transport.entitlements" "$output"
