#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
output=${1:?output static library}
mkdir -p "$(dirname -- "$output")"
work=$(mktemp -d "$(dirname -- "$output")/runtime-ipc.XXXXXX")
trap 'rm -rf "$work"' EXIT HUP INT TERM
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O2 -Wall -Wextra -Werror \
    -c "$here/unix.c" -o "$work/unix.o"
xcrun libtool -static -o "$output" "$work/unix.o"
