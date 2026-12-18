#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

: "${ANDROID_SERIAL:?Set ANDROID_SERIAL to the target device serial}"
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../../build/ikernel-validation"
mkdir -p "$out"
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -std=c17 \
    -O2 -Wall -Wextra -Werror "$here/display-probe.c" -o "$out/display-probe-host"
codesign --force --sign - "$out/display-probe-host"

adb -s "$ANDROID_SERIAL" shell -T 'run-as dev.iosruntime.ikernel sh -c "
    root=files/iosruntime-ikernel/root
    test -f \$root/usr/lib/dyld &&
    mkdir -p \$root/private/var/tmp/display-host-home/tmp \$root/usr/local/bin &&
    cat > \$root/usr/local/bin/display-probe-host &&
    chmod 755 \$root/usr/local/bin/display-probe-host
"' < "$out/display-probe-host"
printf '%s\n' 'Guest executable: /usr/local/bin/display-probe-host' \
    'Guest home: /private/var/tmp/display-host-home'
