#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
usage() {
    echo 'Usage: ANDROID_SERIAL=SERIAL scripts/run-carplay.sh [--root PREPARED_ROOT] [--device-root] [--no-build]'
    echo 'Defaults: local/firmware/root. IOSRUNTIME_TEST_SECONDS defaults to 86400.'
}
root="$repo/local/firmware/root"
prepared_device=0
build=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --help) usage; exit 0 ;;
        --device-root) prepared_device=1; shift ;;
        --no-build) build=0; shift ;;
        --root)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            root=$2; shift 2 ;;
        *) usage >&2; exit 2 ;;
    esac
done
[[ $prepared_device == 1 || -d $root ]] || { usage >&2; exit 2; }
if [[ $prepared_device == 0 ]]; then
    root=$(cd "$root" && pwd)
    [[ -f $root/System/Library/Caches/idroid/registry.bin &&
       -f $root/System/Library/xpc/launchd.plist &&
       -x $root/usr/libexec/carkitd && -x $root/usr/sbin/cfprefsd ]] || {
        echo 'Prepared root requires registry.bin, launchd.plist, carkitd and cfprefsd.' >&2
        exit 1
    }
fi
: "${ANDROID_SERIAL:?select the Android device}"

cd "$repo"
if [[ $prepared_device == 1 && $build == 1 ]]; then
    build=0
fi
if [[ $build == 1 ]]; then
    ipa="$repo/local/apps/amap.ipa"
    gradle_args=(:app:assembleDebug -PruntimeFirmwareRoot="$root")
    if [[ -f $ipa ]]; then gradle_args+=(-PruntimeAmapIpa="$ipa"); fi
    ./gradlew "${gradle_args[@]}"
    adb -s "$ANDROID_SERIAL" install -r "$repo/app/build/outputs/apk/debug/app-debug.apk"
fi
if [[ $prepared_device == 0 || -n ${IKERNEL:-} || -x $repo/app/build/ikernel/ikernel ]]; then
    export IKERNEL=${IKERNEL:-"$repo/app/build/ikernel/ikernel"}
    [[ -x $IKERNEL ]] || {
        echo "Missing executable kernel: $IKERNEL; build it with ./gradlew :app:buildIkernel." >&2
        exit 1
    }
fi
baseline=${IOSRUNTIME_DEVICE_ROOT:-/data/local/tmp/iosruntime-androidruntime-carplay}
export IOSRUNTIME_DEVICE_ROOT="$baseline"
if ! adb -s "$ANDROID_SERIAL" shell -T "test -x '$baseline/root/usr/libexec/carkitd'"; then
    [[ $prepared_device == 0 ]] || { echo 'Device CarPlay baseline is missing' >&2; exit 1; }
    if [[ ! -x build/android/fwprep ]]; then scripts/build-fwprep.sh android; fi
    FWPREP_ANDROID="$repo/build/android/fwprep" tools/ikernel/deploy-root.sh shell --root "$root"
fi
export IOSRUNTIME_FIRMWARE_ROOT="$baseline/root"
export IOSRUNTIME_TEST_SECONDS=${IOSRUNTIME_TEST_SECONDS:-86400}
exec guest/runtime-render/test-backboard.sh --carplay
