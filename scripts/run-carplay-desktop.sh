#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Launch the native CarPlay.app/DashBoard desktop with a local test display or a wireless receiver.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
usage() {
    echo 'Usage: ANDROID_SERIAL=SERIAL scripts/run-carplay-desktop.sh [--wireless] [--no-resource-push] [--capture-panel] [--ipa APP_IPA]... [--seconds N]'
    echo 'Use --wireless for an external receiver. Default duration is 300s wireless or 30s local.'
}
app="$repo/local/carplay/CarPlay.app"
resources="$repo/local/carplay/resources"
push_resources=1
export IOSRUNTIME_WIRELESS_DISPLAY=0
panel=--show-panel
seconds=${IOSRUNTIME_TEST_SECONDS:-}
extra_ipas=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --help) usage; exit 0 ;;
        --wireless) export IOSRUNTIME_WIRELESS_DISPLAY=1; shift ;;
        --no-resource-push) push_resources=0; shift ;;
        --capture-panel) panel=--capture-panel; shift ;;
        --ipa)
            [[ $# -ge 2 && -f $2 ]] || { usage >&2; exit 2; }
            extra_ipas+=("$(cd "$(dirname "$2")" && pwd)/$(basename "$2")")
            shift 2 ;;
        --seconds)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            seconds=$2; shift 2 ;;
        *) usage >&2; exit 2 ;;
    esac
done
[[ -d $app && -d $resources/System ]] || { echo 'Missing local/carplay app or resources.' >&2; exit 1; }
: "${ANDROID_SERIAL:?select the Android device}"
cd "$repo"
baseline=/data/local/tmp/iosruntime-androidruntime-carplay
resources_remote=/data/local/tmp/iosruntime-carplay-resources
if ! adb -s "$ANDROID_SERIAL" shell -T "test -x '$baseline/root/usr/libexec/carkitd' && test -x '$baseline/root/usr/libexec/backboardd'"; then
    echo 'Device CarPlay baseline is missing; run scripts/run-carplay.sh first.' >&2
    exit 1
fi
if [[ $push_resources == 1 ]]; then
    echo 'Pushing CarPlay framework resources...'
    adb -s "$ANDROID_SERIAL" shell -T "rm -rf '$resources_remote' && mkdir -p '$resources_remote'"
    tar -C "$resources" -cf - System | adb -s "$ANDROID_SERIAL" shell -T "tar -C '$resources_remote' -xf -"
fi
export IOSRUNTIME_DEVICE_ROOT="$baseline"
export IOSRUNTIME_FIRMWARE_ROOT="$baseline/root"
export IOSRUNTIME_CARPLAY_RESOURCES="$resources_remote"
export IKERNEL="$repo/app/build/ikernel/ikernel"
export IOSRUNTIME_CARPLAY_APP="$app"
if [[ $IOSRUNTIME_WIRELESS_DISPLAY == 1 ]]; then
    export IOSRUNTIME_TEST_SECONDS=${seconds:-300}
else
    export IOSRUNTIME_TEST_SECONDS=${seconds:-30}
fi
if [[ ${#extra_ipas[@]} -gt 0 ]]; then
    export IOSRUNTIME_EXTRA_IPAS_JSON
    IOSRUNTIME_EXTRA_IPAS_JSON=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${extra_ipas[@]}")
fi
if [[ $panel == --show-panel ]]; then
    apk=$(adb -s "$ANDROID_SERIAL" shell -T 'pm path dev.androidruntime.ikernel' | tr -d '\r' | sed -n 's/^package://p' | head -1)
    [[ -n $apk ]] || { echo 'Install app/build/outputs/apk/debug/app-debug.apk before starting the viewer.' >&2; exit 1; }
    gpu_remote=${apk%/*}/lib/arm64
    export IOSRUNTIME_GPU_SOCKET=@androidruntime-gpu
    gpu_dir="$baseline/gpu-cache"
    adb -s "$ANDROID_SERIAL" shell -T 'am force-stop dev.androidruntime.ikernel; pkill -9 libruntimegpu.so 2>/dev/null || true; pkill -9 libdisplayrelay.so 2>/dev/null || true' || true
    adb -s "$ANDROID_SERIAL" shell -T "mkdir -p '$gpu_dir'"
    case ${ANDROIDRUNTIME_GPU_DRIVER:-turnip} in
        system) driver_args= ;;
        turnip) driver_args="--driver '$gpu_remote'" ;;
        *) echo 'ANDROIDRUNTIME_GPU_DRIVER must be system or turnip.' >&2; exit 2 ;;
    esac
    adb -s "$ANDROID_SERIAL" shell -T "cd '$gpu_remote'; LD_LIBRARY_PATH='$gpu_remote' HOME='$gpu_dir' nohup ./libruntimegpu.so $driver_args --display 'run-as dev.androidruntime.ikernel $gpu_remote/libdisplayrelay.so' --mode 1280x720 '$IOSRUNTIME_GPU_SOCKET' > '$baseline/gpu-host.log' 2>&1 </dev/null & echo \$!" > "$repo/build/carplay-gpu.pid"
    gpu_pid=$(tr -d '\r' < "$repo/build/carplay-gpu.pid")
    trap 'adb -s "$ANDROID_SERIAL" shell -T "kill $gpu_pid" >/dev/null 2>&1 || true' EXIT
    ready=0
    for ((attempt=0; attempt<100; attempt++)); do
        if adb -s "$ANDROID_SERIAL" shell -T "cat /proc/net/unix" | grep -q 'androidruntime-gpu'; then
            ready=1; break
        fi
        sleep 0.1
    done
    [[ $ready == 1 ]] || { echo 'GPU host did not open its socket; inspect build/carplay-gpu.log on device.' >&2; exit 1; }
fi
guest/runtime-render/test-backboard.sh --carplay-desktop --external-scene --initialize-workspace --with-cmm-agent-persona "$panel"
