#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$(dirname "$1")"
repo=$(cd "$here/../../.." && pwd)
xpc_library=${RUNTIME_XPC_LIBRARY:-}
if [ -z "$xpc_library" ]; then
    (cd "$repo" && ./gradlew :app:buildGuestXpc)
    xpc_library="$repo/app/build/xpc/iphoneos-arm64e/libruntime_xpc.a"
fi
xcrun --sdk iphoneos clang -arch arm64e -miphoneos-version-min=17.0 -fobjc-arc -Wall -Wextra -Werror -framework Foundation "$here/main.m" "$here/service.m" "$here/execution.c" "$xpc_library" -o "$1"
codesign --force --sign - "$1"
