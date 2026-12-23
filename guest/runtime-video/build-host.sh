#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
java="$here/../../app/src/main/java/dev/iosruntime/ikernel"
sdk=${ANDROID_HOME:-"$HOME/Library/Android/sdk"}
jar="$sdk/platforms/android-35/android.jar"
out=$1
mkdir -p "$out/video-classes"
javac --release 11 -cp "$jar" -d "$out/video-classes" "$java/VideoEncoderLink.java" "$java/AvcProtocol.java" "$here/VideoEncoderHost.java"
"$sdk/build-tools/35.0.1/d8" --lib "$jar" --min-api 29 --output "$out/video-host.jar" "$out"/video-classes/dev/iosruntime/ikernel/*.class
