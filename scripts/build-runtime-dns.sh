#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$(dirname "$1")"
. "$repo/guest/xpc/prepare.sh" "$1" "$repo/guest/xpc"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O1 -fblocks \
    -framework CoreFoundation -framework SystemConfiguration "$repo/guest/runtime-services/dns/idroid-dns.c" "$xpc_library" -o "$1"
codesign --force --sign - --entitlements "$repo/guest/runtime-services/dns/idroid-dns.entitlements" "$1"
