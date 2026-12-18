#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
usage() {
    echo 'Usage: ANDROID_SERIAL=SERIAL scripts/run-amap.sh --root PREPARED_ROOT --ipa AMAP_IPA'
    echo 'Defaults: local/firmware/root, local/apps/amap.ipa, local/gpu/{bin,lib,driver}.'
    echo 'Options: --device-root (reuse deployed baseline), --no-build, --capture-panel.'
    echo 'IOSRUNTIME_TEST_SECONDS defaults to 86400.'
}
root="$repo/local/firmware/root"
ipa="$repo/local/apps/amap.ipa"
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
[[ -f $ipa && ( $prepared_device == 1 || -d $root ) ]] || { usage >&2; exit 2; }
if [[ $prepared_device == 0 ]]; then root=$(cd "$root" && pwd); fi
ipa=$(cd "$(dirname "$ipa")" && pwd)/$(basename "$ipa")
if [[ $prepared_device == 0 ]]; then
[[ -f $root/System/Library/Caches/idroid/registry.bin &&
   -f $root/System/Library/xpc/launchd.plist &&
   -f $root/usr/libexec/backboardd && -f $root/usr/sbin/cfprefsd ]] || {
    echo 'Prepared root requires registry.bin, launchd.plist, backboardd and cfprefsd.' >&2
    exit 1
}
for asset in usr/share/langid/langid.inv usr/share/icu \
    System/Library/PrivateFrameworks/FontServices.framework/CorePrivate/PingFangUI.ttc \
    System/Library/PrivateFrameworks/CoreUI.framework \
    System/Library/FeatureFlags/Domain/UIKit.plist \
    System/Library/PrivateFrameworks/CoreMaterial.framework/platformContentLight.materialrecipe \
    System/Library/PrivateFrameworks/CoreMaterial3D.framework/default.metallib \
    System/Library/PrivateFrameworks/MaterialKit.framework/Assets.car \
    System/Library/HIDPlugins/ServicePlugins/IOHIDEventServicePlugin.plugin; do
    [[ -e $root/$asset ]] || { echo "Prepared root is missing $asset" >&2; exit 1; }
done
fi
: "${ANDROID_SERIAL:?select the Android device}"

cd "$repo"
if [[ $build == 1 ]]; then
    ./gradlew :app:assembleDebug
    if [[ ! -x build/android/fwprep ]]; then scripts/build-fwprep.sh android; fi
fi
baseline=/data/local/tmp/iosruntime-androidruntime-amap
export IOSRUNTIME_DEVICE_ROOT="$baseline"
if ! adb -s "$ANDROID_SERIAL" shell -T "test -d '$baseline/root'"; then
    [[ $prepared_device == 0 ]] || { echo "Device baseline is missing" >&2; exit 1; }
    tools/ikernel/deploy-root.sh shell --root "$root"
fi
adb -s "$ANDROID_SERIAL" shell -T 'pm path dev.androidruntime.ikernel' | grep -q '^package:' || {
    echo 'Install app/build/outputs/apk/debug/app-debug.apk before starting the viewer.' >&2
    exit 1
}
gpu_remote=${ANDROIDRUNTIME_GPU_REMOTE:-$baseline/render/gpu}
if [[ -z ${ANDROIDRUNTIME_GPU_REMOTE:-} ]]; then
    gpu_dir=${ANDROIDRUNTIME_GPU_DIR:-$repo/local/gpu}
    [[ -x $gpu_dir/bin/gpu-host && -d $gpu_dir/lib && -d $gpu_dir/driver ]] || {
        echo 'Provide local/gpu/{bin,lib,driver}; see tools/gpu/README.md.' >&2
        exit 1
    }
    adb -s "$ANDROID_SERIAL" shell -T "mkdir -p '$gpu_remote'"
    adb -s "$ANDROID_SERIAL" push "$gpu_dir/." "$gpu_remote/" >/dev/null
fi
export IOSRUNTIME_GPU_SOCKET=@androidruntime-amap
display_args=
if [[ $panel == --show-panel ]]; then
    apk=$(adb -s "$ANDROID_SERIAL" shell -T 'pm path dev.androidruntime.ikernel' | tr -d '\r' | sed -n 's/^package://p' | head -1)
    relay=${apk%/*}/lib/arm64/libdisplayrelay.so
    adb -s "$ANDROID_SERIAL" shell -T "test -x '$relay'" || {
        echo 'Install the APK containing libdisplayrelay.so before starting GPU display.' >&2
        exit 1
    }
    display_args="--display 'run-as dev.androidruntime.ikernel $relay' --mode 1170x2532"
fi
adb -s "$ANDROID_SERIAL" shell -T "cd '$gpu_remote'; LD_LIBRARY_PATH='$gpu_remote/lib' nohup bin/gpu-host --driver '$gpu_remote/driver' $display_args '$IOSRUNTIME_GPU_SOCKET' > '$baseline/gpu-host.log' 2>&1 </dev/null & echo \$!" > "$repo/build/amap-gpu.pid"
gpu_pid=$(tr -d '\r' < "$repo/build/amap-gpu.pid")
trap 'adb -s "$ANDROID_SERIAL" shell -T "kill $gpu_pid" >/dev/null 2>&1 || true' EXIT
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
export IKERNEL="$repo/app/build/ikernel/ikernel"
export FWPREP="$repo/build/android/fwprep"
export IOSRUNTIME_DEVICE_ROOT="$baseline"
export IOSRUNTIME_FIRMWARE_ROOT="$baseline/root"
export IOSRUNTIME_TEST_IPA="$ipa"
export IOSRUNTIME_TEST_SECONDS=${IOSRUNTIME_TEST_SECONDS:-86400}
guest/runtime-render/test-backboard.sh --external-scene --initialize-workspace --with-notifyd --with-cmm-agent-persona "$panel"
