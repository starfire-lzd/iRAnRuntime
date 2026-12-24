#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../../build/runtime-trustd/runtime-trustd"}
mkdir -p "$(dirname "$output")"
. "$here/../../xpc/prepare.sh" "$output" "$here/../../xpc"
. "$here/../../ipc/prepare.sh" "$output" "$here/../../ipc"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O2 -Wall -Wextra -Werror \
    -fblocks -framework Foundation "$here/main.m" "$ipc_library" "$xpc_library" -o "$output"
codesign --force --sign - "$output"
