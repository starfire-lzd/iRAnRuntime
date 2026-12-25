#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
bin=$1
tree=$2
assets=$3
archives=$4
shift 4
root=$(cd "$(dirname "$0")" && pwd)
clang=$(xcrun --sdk iphoneos --find clang)
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
mac=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p "$tree"
identity=$(printf '%s\n' "$clang" "$sdk" "$mac"
    "$clang" --version
    xcrun --sdk iphoneos --show-sdk-build-version
    xcrun --sdk macosx --show-sdk-build-version)
if [[ ! -f "$tree/toolchain.txt" || "$(cat "$tree/toolchain.txt")" != "$identity" ]]; then
    rm -rf "$tree/ninja"
    printf '%s\n' "$identity" > "$tree/toolchain.txt"
fi
"$bin/cmake" -S "$root" -B "$tree/ninja" -G Ninja \
    -DCMAKE_MAKE_PROGRAM="$bin/ninja" -DCMAKE_TOOLCHAIN_FILE="$root/cmake/iPhoneOS.cmake" \
    -DCMAKE_C_COMPILER="$clang" -DCMAKE_OBJC_COMPILER="$clang" -DCMAKE_OSX_SYSROOT="$sdk" \
    -DMAC_SDK="$mac" -DGUEST_ASSETS:PATH="$assets" -DARCHIVE_ROOT:PATH="$archives"
"$bin/cmake" --build "$tree/ninja" --target "$@"
