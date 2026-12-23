#!/bin/sh
# Build the standalone setup prompt presenter helper.
set -eu
out=${1:?output binary}
root=$(cd "$(dirname "$0")" && pwd)
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p "$(dirname "$out")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -fobjc-arc -isysroot "$sdk" \
    -framework Foundation -O2 "$root/main.m" -o "$out"
codesign --force --sign - --entitlements "$root/entitlements.plist" "$out" >/dev/null
