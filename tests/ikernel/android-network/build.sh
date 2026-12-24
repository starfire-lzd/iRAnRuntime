#!/bin/bash
set -eu
cd "$(dirname "$0")"
repo=$(cd ../../.. && pwd)
mkdir -p "$repo/build"
out=$(mktemp -d "$repo/build/network-bridge.XXXXXX")
cp Probe.java AndroidManifest.xml "$out/"
cd "$out"
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
bt="$sdk/build-tools/35.0.1"
api="$sdk/platforms/android-35/android.jar"
schemas=()
for schema in "$repo"/scripts/hostlink-*.json; do schemas+=(--schema "$schema"); done
python3 "$repo/scripts/generate-protocol.py" "${schemas[@]}" --java "$out/HostLinkProtocol.java"
javac -source 8 -target 8 -cp "$api" -d . "$repo"/app/src/main/java/*/*/*/{AndroidWifiBridge,WifiScanIes,WifiNetworks,WifiLink,WifiCodec,HostDevice}.java "$repo"/app/src/main/java/dev/iosruntime/ipc/*.java "$repo/app/src/debug/java/dev/iosruntime/ikernel/HostLinkTcpProxy.java" HostLinkProtocol.java Probe.java
"$bt/d8" --lib "$api" --min-api 33 --output . dev/iosruntime/ikernel/*.class dev/iosruntime/ipc/*.class
"$bt/aapt2" link -I "$api" --manifest AndroidManifest.xml -o bridge.apk
zip -q bridge.apk classes.dex
"$bt/apksigner" sign --ks ~/.android/debug.keystore --ks-pass pass:android bridge.apk
echo "$out/bridge.apk"
