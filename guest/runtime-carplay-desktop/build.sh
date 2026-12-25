#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-carplay-desktop/libRuntimeCarPlayDesktop.dylib"}
mkdir -p "$(dirname "$output")"
repo=$(cd "$here/../.." && pwd)
ipc_library=${RUNTIME_IPC_LIBRARY:-}
if [ -z "$ipc_library" ]; then
    (cd "$repo" && ./gradlew :app:buildGuestIpc)
    ipc_library="$repo/app/build/ipc/iphoneos-arm64e/libruntime_ipc.a"
fi
xcrun --sdk iphoneos clang -target arm64e-apple-ios17.0 -dynamiclib -fobjc-arc -O1 -Wall -Wextra -Werror \
    -framework Foundation -framework UIKit -ldns_services -framework CoreGraphics -framework QuartzCore -framework CoreLocation \
    -install_name /usr/local/lib/libRuntimeCarPlayDesktop.dylib "$here/main.m" "$here/../../app/src/main/cpp/kernel/hostlink/protocol.c" "$ipc_library" -o "$output"
codesign --force --sign - "$output"
