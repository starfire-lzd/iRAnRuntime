#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
: "${ANDROID_SERIAL:?select the Android device}"
repo=$(cd "$(dirname "$0")/.." && pwd)
adb -s "$ANDROID_SERIAL" install -r "$repo/app/build/outputs/apk/debug/app-debug.apk"
adb -s "$ANDROID_SERIAL" shell -T 'am start -W -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.NativePanelActivity'
echo '高德地图（iOS）已安装并启动。'
