#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
: "${ANDROID_SERIAL:?select the Android device}"
repo=$(cd "$(dirname "$0")/.." && pwd)
run=${1:?Usage: scripts/resume-amap.sh build/runtime-render/backboard.RUN [--capture-only]}
base=$(tr -d '\r\n' < "$run/device-root")
[[ $base =~ ^/data/local/tmp/iosruntime-androidruntime-backboard\.[a-zA-Z0-9]+$ ]] || exit 2
panel=${ANDROIDRUNTIME_PANEL_PORT:-39774}
gpu=${ANDROIDRUNTIME_GPU_REMOTE:-/data/local/tmp/iosruntime-androidruntime-amap/render/gpu}
socket=@androidruntime-amap
display_args=
if [[ ${2:-} != --capture-only ]]; then
    apk=$(adb -s "$ANDROID_SERIAL" shell -T 'pm path dev.androidruntime.ikernel' | tr -d '\r' | sed -n 's/^package://p' | head -1)
    relay=${apk%/*}/lib/arm64/libdisplayrelay.so
    adb -s "$ANDROID_SERIAL" shell -T "test -x '$relay'" || {
        echo 'Install the APK containing libdisplayrelay.so before starting GPU display.' >&2
        exit 1
    }
    display_args="--display 'run-as dev.androidruntime.ikernel $relay' --mode 1170x2532"
fi
adb -s "$ANDROID_SERIAL" push "$repo/app/build/ikernel/ikernel" "$base/ikernel" >/dev/null
adb -s "$ANDROID_SERIAL" shell -T "mkdir -p '$base/root/System/Library/PrivateFrameworks/HDRProcessing.framework'"
scratch=$(adb -s "$ANDROID_SERIAL" shell -T "mktemp -d '$base/live.XXXXXX'" | tr -d '\r')
printf '%s\n' "$scratch" > "$run/live-scratch"
gpu_pid=$(adb -s "$ANDROID_SERIAL" shell -T "cd '$gpu'; LD_LIBRARY_PATH='$gpu/lib' nohup bin/gpu-host --driver '$gpu/driver' $display_args '$socket' > '$scratch/gpu.log' 2>&1 </dev/null & echo \$!" | tr -d '\r')
cleanup() {
    adb -s "$ANDROID_SERIAL" shell -T "kill '$gpu_pid' 2>/dev/null || true; ps -A -o PID,ARGS | awk '\$0 ~ /ikernel/ {for(i=2;i<=NF;i++) if (\$i==\"$scratch\") print \$1}' | xargs -r kill -9" || true
}
trap cleanup EXIT INT TERM
for ((attempt=0; attempt<100; attempt++)); do
    if adb -s "$ANDROID_SERIAL" shell -T "cat /proc/net/unix" | grep -q 'androidruntime-amap'; then
        break
    fi
    sleep 0.1
done
adb -s "$ANDROID_SERIAL" shell -T "cat /proc/net/unix" | grep -q 'androidruntime-amap' || {
    echo 'GPU host did not open its socket; inspect the GPU log.' >&2
    exit 1
}
if [[ ${2:-} != --capture-only ]]; then
    adb -s "$ANDROID_SERIAL" shell -T "am start -W -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.NativePanelActivity --ei panel_port '$panel'"
fi
adb -s "$ANDROID_SERIAL" shell -T "cd '$base'; ./ikernel --pid 1 --root '$base/root' --scratch '$scratch' --gpu '$socket' --gpu-only AMapiPhone --gpu-only backboardd --system-env CA_DISABLE_PRECOMPILED_PIPELINES=1 --system-env CA_DISABLE_COMPRESSED_CG_IMAGES=1 --system-env RB_DISABLE_GPU=1 --system-env CA_DISABLE_COMPUTE_BLUR=1 --system-env CA_DISABLE_BACKDROP_COMPUTE=1 --system-env CA_FORCE_FP16_FRAMEBUFFER=1 --panel-port '$panel' --log missing,load,frames --only backboardd,runtime-scene-host,AMapiPhone,runtime-trustd --guest-env OS_ACTIVITY_DT_MODE=1 --system-env IOSRUNTIME_EXTERNAL_SCENE_HOST=1 /usr/local/bin/launch-backboard > '$scratch/guest.log' 2>&1"
