#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
: "${ANDROID_SERIAL:?select an Android device with the staged shell root}"
device="${IOSRUNTIME_DEVICE_ROOT:-/data/local/tmp/iosruntime-ikernel}"
output="$repo/build/runtime-render"
mkdir -p "$output"

case "${1:-}" in
    '') pixels=; log="$output/bootstrap.log" ;;
    --require-pixels) pixels=--require-pixels; log="$output/pixels.log" ;;
    *) echo "usage: $0 [--require-pixels]" >&2; exit 1 ;;
esac

"$here/build.sh" "$output/runtime-render-test"
"$repo/guest/runtime-manager/build.sh" "$output/runtime-manager-render-test"
adb shell "test -x '$device/ikernel' && test -d '$device/root/usr/local/bin'"
adb push "$output/runtime-render-test" "$output/runtime-manager-render-test" \
    "$device/root/usr/local/bin/" >/dev/null
adb shell "cd '$device' && chmod 755 root/usr/local/bin/runtime-render-test \
    root/usr/local/bin/runtime-manager-render-test && mkdir -p render-provider-test"

status=0
adb shell "cd '$device' && timeout 15 ./ikernel --pid 1 --root '$device/root' \
    --scratch '$device/render-provider-test' --panel-port 0 --log trap \
    --only runtime-manager-render-test,runtime-render-test \
    /usr/local/bin/runtime-manager-render-test \
    --provider com.apple.CARenderServer /usr/local/bin/runtime-render-test \
    --app /usr/local/bin/runtime-render-test --lookup-probe $pixels" >"$log" 2>&1 || status=$?
sed -n '/^\[pid [0-9]* fd 2\] RuntimeRender /p' "$log"
echo "Log: $log"
if [ "$status" -ne 0 ]; then
    exit "$status"
fi

if [[ -n $pixels ]]; then
    for color in blue red; do
        adb pull "$device/root/private/var/tmp/runtime-render-$color.ppm"             "$output/runtime-render-$color.ppm"
    done
fi

# CADisplay has verified the remote virtual display. Check both submitted
# color transactions reached QuartzCore. Their payloads are larger than the
# context invalidation messages sent during teardown.
awk '
    /RuntimeRender remote context=[1-9][0-9]* valid=1/ { context = 1 }
    context && /rcv id 40002 size / && $5 + 0 > 100 { commits++ }
    END { exit !(commits >= 2) }
' "$log"
