#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$(dirname "$1")"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O1 -fblocks \
    -framework CoreFoundation -framework SystemConfiguration "$repo/guest/dns/idroid-dns.c" -o "$1"
codesign --force --sign - --entitlements "$repo/guest/dns/idroid-dns.entitlements" "$1"
