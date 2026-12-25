#!/bin/sh
# Build the standalone setup prompt presenter helper.
set -eu
out=${1:?output binary}
root=$(cd "$(dirname "$0")" && pwd)
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p "$(dirname "$out")"
repo=$(cd "$root/../../.." && pwd)
ipc_library=${RUNTIME_IPC_LIBRARY:-}
if [ -z "$ipc_library" ]; then
    (cd "$repo" && ./gradlew :app:buildGuestIpc)
    ipc_library="$repo/app/build/ipc/iphoneos-arm64e/libruntime_ipc.a"
fi
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -fobjc-arc -isysroot "$sdk" \
    -framework Foundation -O2 "$root/main.m" "$root/prompt-protocol.c" "$ipc_library" -o "$out"
codesign --force --sign - --entitlements "$root/entitlements.plist" "$out" >/dev/null
