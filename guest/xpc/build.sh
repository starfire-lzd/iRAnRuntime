#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
output=${1:?output archive}
mkdir -p "$(dirname "$output")"
work=$(mktemp -d "$(dirname "$output")/runtime-xpc.XXXXXX")
trap 'rm -rf "$work"' EXIT
for source in bootstrap listener; do
    xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O2 -Wall -Wextra -Werror -std=c17 -fblocks \
        -c "$here/$source.c" -o "$work/$source.o"
done
xcrun libtool -static -o "$output" "$work/bootstrap.o" "$work/listener.o"
