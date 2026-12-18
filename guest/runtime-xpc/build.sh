#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
if [[ $# != 1 || $1 != /* ]]; then
  echo "usage: $0 /absolute/path/to/runtime-xpc" >&2
  exit 2
fi
source_dir=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -p -- "$(dirname -- "$1")"
xcrun --sdk iphoneos clang -arch arm64e -miphoneos-version-min=17.0 -fblocks \
  -Wall -Wextra -Werror -O2 "$source_dir/echo.c" -o "$1"
codesign --force --sign - "$1"
codesign --verify --strict "$1"
