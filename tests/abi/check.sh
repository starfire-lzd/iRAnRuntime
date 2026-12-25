#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../../build/abi"
mode=${1:-xnu}
mkdir -p "$out/xnu" "$out/guest"
for name in memory_entry_protection dyldinfo pthread_defaults; do
  case "$mode" in
    build)
      xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=27.0 -O1 -g "$here/$name.c" -o "$out/guest/abi-$name"
      codesign -s - "$out/guest/abi-$name"
      ;;
    xnu)
      xcrun --sdk macosx clang -arch arm64 -O1 -g "$here/$name.c" -o "$out/xnu/$name"
      "$out/xnu/$name" > "$out/xnu/$name.log" 2>&1
      sed -n 's/^@ //p' "$out/xnu/$name.log" > "$out/xnu/$name.txt"
      /usr/bin/diff -u "$here/expected/$name.txt" "$out/xnu/$name.txt"
      ;;
    compare)
      records=${2:?usage: check.sh compare RECORD_DIRECTORY}
      sed -n 's/^@ //p' "$records/$name.log" | tr -d '\r' > "$out/$name.txt"
      /usr/bin/diff -u "$here/expected/$name.txt" "$out/$name.txt"
      ;;
    *) echo 'usage: check.sh [xnu|build|compare RECORD_DIRECTORY]' >&2; exit 2 ;;
  esac
  echo "$mode: $name passed"
done
