#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-audio/check"}
mkdir -p "$(dirname "$output")"
xcrun --sdk macosx clang -std=c11 -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
    "$here/runtime-audio-check.c" "$here/../../app/src/main/cpp/kernel/hostlink/protocol.c" -framework CoreFoundation -o "$output"
"$output"
