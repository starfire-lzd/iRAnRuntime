#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -fobjc-arc -Wall -Wextra -Werror \
    -framework Foundation "$here/register-applications.m" -o "$1"
codesign --force --sign - --generate-entitlement-der \
    --entitlements "$here/../entitlements/runtime-installer.plist" "$1"
