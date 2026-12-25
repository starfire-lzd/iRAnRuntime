#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
: "${ANDROID_SERIAL:?Set ANDROID_SERIAL to the target device serial}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
adb=${ADB:-adb}
remote=/data/local/tmp/iosruntime-ikernel
out=${IKERNEL_VALIDATION_DIR:-"$repo/build/ikernel-validation"}
manager=runtime-manager-prefs-m3
client=runtime-preferences-m3
device() { "$adb" -s "$ANDROID_SERIAL" shell -T "$1"; }

device "test -x '$remote/ikernel' && test -x '$remote/root/usr/sbin/cfprefsd'" || {
    echo "Prepare the shell root and system resources with tools/ikernel/deploy-root.sh." >&2
    exit 1
}
mkdir -p "$out"
(cd "$repo" && ./gradlew :app:buildRuntimeManager :app:buildRuntimeServices)
cp -p "$repo/app/build/generated/guest/assets/RuntimeManager" "$out/$manager"
cp -p "$repo/app/build/generated/guest/assets/RuntimeServices" "$out/runtime-services"
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -Wall -Wextra -Werror \
    -framework CoreFoundation "$repo/tests/ikernel/preferences.c" -o "$out/$client"
codesign --force --sign - "$out/$client"
device "mkdir -p '$remote/root/usr/local/bin'"
for name in "$manager" "$client" runtime-services; do
    target=$remote/root/usr/local/bin/$name
    if [[ $name == "$manager" ]]; then target=$remote/root/usr/local/bin/runtime-manager; fi
    staged=$(device "mktemp '$target.XXXXXX'")
    device "cat >'$staged' && chmod 755 '$staged' && mv -f '$staged' '$target'" <"$out/$name"
done

device "mkdir -p '$remote/root/usr/local/share/runtime'; cat > '$remote/root/usr/local/share/runtime/providers.plist'" < "$repo/guest/runtime-manager/providers.plist"

marker=$(uuidgen)
scratch=$(device "mktemp -d '$remote/m3-prefs.XXXXXX'")
for mode in write read; do
    log=$out/m3-k70-prefs-$mode.log
    device "mkdir '$scratch/$mode'"
    device "'$remote/ikernel' --root '$remote/root' --scratch '$scratch/$mode' --pid 1 \
        --panel-port 0 --log missing,trap,path --only 'runtime-manager,cfprefsd,$client' \
        '/usr/local/bin/runtime-manager' --probe-exec '/usr/local/bin/$client' '$mode' '$marker'" >"$log" 2>&1
    grep -q 'posix_spawn /usr/sbin/cfprefsd -> pid' "$log"
    grep -m 1 "^\[pid [0-9][0-9]* fd 1\] RuntimePreferences $mode: PASS$" "$log"
done
