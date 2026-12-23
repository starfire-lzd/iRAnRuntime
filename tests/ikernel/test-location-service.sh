#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
: "${ANDROID_SERIAL:?select the Android device}"
base=${1:?expected the prepared device runtime directory}
out=$(mktemp -d "$repo/build/location-service.XXXXXX")
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O1 -fobjc-arc \
    -framework Foundation -framework CoreLocation -framework CoreMotion "$repo/tests/ikernel/location-service.m" -o "$out/location-service"
codesign --force --sign - "$out/location-service"
adb -s "$ANDROID_SERIAL" push "$out/location-service" "$base/root/usr/local/bin/location-service" >/dev/null
# The foreground Android viewer supplies real locations and compass samples.
adb -s "$ANDROID_SERIAL" shell "cd '$base'; s=\$(mktemp -d location-check.XXXXXX); \
    timeout -k 2 30 ./ikernel --pid 1 --root root --scratch \"\$s\" --panel-port 0 \
    --log trap --only location-service --guest-env OS_ACTIVITY_DT_MODE=1 \
    /usr/local/bin/runtime-manager \
    --app-env DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib \
    --app /usr/local/bin/location-service" > "$out/device.log" 2>&1
rg 'LOCATION fix=|LOCATION motion|LOCATION altimeter|LOCATION error=|PASSED|FAILED' "$out/device.log"
rg -q 'PASSED location updates=' "$out/device.log"
printf 'Evidence: %s\n' "$out"
