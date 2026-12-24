#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo=$(CDPATH='' cd -- "$here/../.." && pwd)
output=${1:-"$repo/build/runtime-scene-host/runtime-scene-host"}
mkdir -p "$(dirname -- "$output")"
. "$here/../ipc/prepare.sh" "$output" "$here/../ipc"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -fobjc-arc \
    -Wall -Wextra -Werror -framework Foundation -framework CoreGraphics -framework QuartzCore \
    "$here/main.m" "$here/control.m" "$here/../runtime-panel-input/foreground.m" -Wl,-sectcreate,__TEXT,__info_plist,"$here/Info.plist" "$here/../../app/src/main/cpp/kernel/hostlink/protocol.c" "$here/control-protocol.c" "$ipc_library" -o "$output"
# QuartzCore 24B156 checks com.apple.QuartzCore.displayable-context on the real caller
# of a displayable remote CAContext. SecTask reads the DER entitlement blob through
# csops, so codesign must embed both the XML and DER forms in LC_CODE_SIGNATURE.
codesign --force --sign - --generate-entitlement-der \
    --entitlements "$repo/guest/entitlements/runtime-displayable-context.plist" "$output"
codesign --verify --strict "$output"
