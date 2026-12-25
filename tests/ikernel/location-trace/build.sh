#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/../../.."
out="$PWD/build/location-trace"
app="$out/Payload/LocationTrace.app"
mkdir -p "$app"
cp tests/ikernel/location-trace/Info.plist "$app/"
TMPDIR="$out" xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=15.0 \
    -fobjc-arc -Wall -Wextra -Werror -framework UIKit -framework CoreLocation -framework Foundation \
    tests/ikernel/location-trace/main.m -o "$app/LocationTrace"
codesign --force --sign - "$app"
cd "$out"
ditto -c -k --keepParent Payload LocationTrace.ipa
