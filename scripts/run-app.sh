#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
usage() {
    echo 'Usage: ANDROID_SERIAL=SERIAL scripts/run-app.sh [--root PREPARED_ROOT] [--no-build]'
    echo 'Default: build, install and open the AndroidRuntime homepage.'
    echo 'Probe: --capture-panel --ipa APP_IPA [--device-root].'
}
root="$repo/local/firmware/root"
ipa=
prepared_device=0
build=1
panel=--show-panel
while [[ $# -gt 0 ]]; do
    case "$1" in
        --help) usage; exit 0 ;;
        --capture-panel) panel=--capture-panel; shift ;;
        --device-root) prepared_device=1; shift ;;
        --no-build) build=0; shift ;;
        --root|--ipa)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            if [[ $1 == --root ]]; then root=$2; else ipa=$2; fi
            shift 2 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if [[ $panel == --capture-panel ]]; then
    [[ -f $ipa && ( $prepared_device == 1 || -d $root ) ]] || { usage >&2; exit 2; }
    ipa=$(cd "$(dirname "$ipa")" && pwd)/$(basename "$ipa")
elif [[ -n $ipa || $prepared_device == 1 ]]; then
    usage >&2; exit 2
fi
if [[ $prepared_device == 0 && -d $root ]]; then root=$(cd "$root" && pwd); fi
: "${ANDROID_SERIAL:?select the Android device}"
cd "$repo"
if [[ $build == 1 ]]; then
    ./gradlew :app:assembleDebug -PruntimeFirmwareRoot="$root"
    if [[ $panel == --show-panel ]]; then
        exec bash "$repo/scripts/deploy-runtime.sh"
    fi
    adb -s "$ANDROID_SERIAL" install -r "$repo/app/build/outputs/apk/debug/app-debug.apk"
    if [[ ! -x build/android/fwprep ]]; then scripts/build-fwprep.sh android; fi
fi
if [[ $panel == --show-panel ]]; then
    adb -s "$ANDROID_SERIAL" shell -T "am start -W -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.RuntimeHomeActivity"
    exit 0
fi
baseline=/data/local/tmp/iosruntime-androidruntime-gpu
export IOSRUNTIME_DEVICE_ROOT="$baseline"
if ! adb -s "$ANDROID_SERIAL" shell -T "test -d '$baseline/root'"; then
    [[ $prepared_device == 0 ]] || { echo "Device baseline is missing" >&2; exit 1; }
    tools/ikernel/deploy-root.sh shell --root "$root"
fi
adb -s "$ANDROID_SERIAL" shell -T 'pm path dev.androidruntime.ikernel' | grep -q '^package:' || {
    echo 'Install app/build/outputs/apk/debug/app-debug.apk before starting the viewer.' >&2
    exit 1
}
apk=$(adb -s "$ANDROID_SERIAL" shell -T 'pm path dev.androidruntime.ikernel' | tr -d '\r' | sed -n 's/^package://p' | head -1)
gpu_remote=${apk%/*}/lib/arm64
export IOSRUNTIME_GPU_SOCKET=@androidruntime-gpu
case ${ANDROIDRUNTIME_GPU_DRIVER:-turnip} in
    system) driver_args= ;;
    turnip) driver_args="--driver '$gpu_remote'" ;;
    *) echo 'ANDROIDRUNTIME_GPU_DRIVER must be system or turnip.' >&2; exit 2 ;;
esac
adb -s "$ANDROID_SERIAL" shell -T "cd '$gpu_remote'; LD_LIBRARY_PATH='$gpu_remote' nohup ./libruntimegpu.so $driver_args '$IOSRUNTIME_GPU_SOCKET' > '$baseline/gpu-host.log' 2>&1 </dev/null & echo \$!" > "$repo/build/app-gpu.pid"
gpu_pid=$(tr -d '\r' < "$repo/build/app-gpu.pid")
trap 'adb -s "$ANDROID_SERIAL" shell -T "kill $gpu_pid" >/dev/null 2>&1 || true' EXIT
for ((attempt=0; attempt<100; attempt++)); do
    if adb -s "$ANDROID_SERIAL" shell -T "cat /proc/net/unix" | grep -q 'androidruntime-gpu'; then
        break
    fi
    sleep 0.1
done
adb -s "$ANDROID_SERIAL" shell -T "cat /proc/net/unix" | grep -q 'androidruntime-gpu' || {
    echo 'GPU host did not open its socket; inspect the GPU log.' >&2
    exit 1
}
export IKERNEL="$repo/app/build/ikernel/ikernel"
export FWPREP="$repo/build/android/fwprep"
export IOSRUNTIME_DEVICE_ROOT="$baseline"
export IOSRUNTIME_FIRMWARE_ROOT="$baseline/root"
export IOSRUNTIME_TEST_IPA="$ipa"
export IOSRUNTIME_TEST_SECONDS=${IOSRUNTIME_TEST_SECONDS:-86400}
guest/runtime-render/test-backboard.sh --external-scene --initialize-workspace --with-notifyd --with-cmm-agent-persona "$panel"
