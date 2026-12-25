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

(cd "$repo" && ./gradlew :app:buildRuntimeRender :app:buildRuntimeManager)
cp -p "$repo/app/build/generated/diagnostic/assets/RuntimeRender" "$output/runtime-render-test"
cp -p "$repo/app/build/generated/guest/assets/RuntimeManager" "$output/runtime-manager-render-test"
python3 - "$repo/guest/runtime-manager/providers.plist" "$output/render-providers.plist" <<'PYPROVIDERS'
import plistlib, sys
from pathlib import Path
providers = plistlib.loads(Path(sys.argv[1]).read_bytes())
providers['Providers'].append({'Label': 'dev.iosruntime.render-probe',
    'Program': '/usr/local/bin/runtime-render-test',
    'ProgramArguments': ['/usr/local/bin/runtime-render-test', 'com.apple.CARenderServer'],
    'MachServices': {'com.apple.CARenderServer': True}})
Path(sys.argv[2]).write_bytes(plistlib.dumps(providers))
PYPROVIDERS
probe_args=$(python3 -c 'import json,sys; print(json.dumps(["--lookup-probe"]+sys.argv[1:]))' ${pixels:+"$pixels"})
status=0
IOSRUNTIME_DEVICE_ROOT="$device" IOSRUNTIME_KEEP_DEVICE_ROOT=1 \
    IOSRUNTIME_PROVIDERS_PLIST="$output/render-providers.plist" \
    IOSRUNTIME_PROBE_PROGRAM="$output/runtime-render-test" IOSRUNTIME_PROBE_ARGS_JSON="$probe_args" \
    IOSRUNTIME_TEST_SECONDS=15 RUNTIME_MANAGER="$output/runtime-manager-render-test" \
    bash "$here/test-backboard.sh" > "$output/render-run.log" 2>&1 || status=$?
run=$(sed -n 's/^Logs: //p' "$output/render-run.log" | head -1)
[[ -n $run && -f $run/guest.log ]] || { cat "$output/render-run.log"; exit 1; }
cp "$run/guest.log" "$log"
target=$(tr -d '\r\n' < "$run/device-root")
cleanup_probe_root() { adb -s "$ANDROID_SERIAL" shell "rm -rf '$target'" >/dev/null 2>&1 || true; }
trap cleanup_probe_root EXIT
sed -n '/^\[pid [0-9]* fd 2\] RuntimeRender /p' "$log"
echo "Log: $log"
if [ "$status" -ne 0 ]; then
    exit "$status"
fi

if [[ -n $pixels ]]; then
    for color in blue red; do
        adb -s "$ANDROID_SERIAL" pull "$target/root/private/var/tmp/runtime-render-$color.ppm"             "$output/runtime-render-$color.ppm"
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
