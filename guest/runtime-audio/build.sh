#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-audio/RuntimeAudio.driver"}
mac_sdk=$(xcrun --sdk macosx --show-sdk-path)
headers="$mac_sdk/System/Library/Frameworks/CoreAudio.framework/Headers"
include_dir=$(mktemp -d)
trap 'rm -rf "$include_dir"' EXIT
mkdir -p "$output"
ln -s "$headers" "$include_dir/CoreAudio"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -std=c11 -O2 -Wall -Wextra -Werror \
    -Wno-unused-parameter -I "$include_dir" \
    -dynamiclib "$here/plugin.c" "$here/../../app/src/main/cpp/kernel/hostlink/protocol.c" -framework CoreFoundation \
    -install_name /System/Library/Audio/Plug-Ins/HAL/RuntimeAudio.driver/RuntimeAudio \
    -o "$output/RuntimeAudio"
cp "$here/Info.plist" "$output/Info.plist"
codesign --force --sign - "$output"
