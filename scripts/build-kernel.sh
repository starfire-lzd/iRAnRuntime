#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
bin="$1/cmake/3.22.1/bin"
"$bin/cmake" -S src/main/cpp -B "$3" -G Ninja -DCMAKE_MAKE_PROGRAM="$bin/ninja" \
    -DCMAKE_TOOLCHAIN_FILE="$1/ndk/$2/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-33 -DCMAKE_BUILD_TYPE=RelWithDebInfo
"$bin/cmake" --build "$3"
