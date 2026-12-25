#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
# Autoconf uses the host diff exit status to install generated headers.
export PATH="/usr/bin:/bin:$PATH"
sdk=$1
ndk=$2
sources=$3
output=$4
bundle_output=$5
repo=$(cd "$(dirname "$0")/.." && pwd)
gpu="$repo/local/gpu"
if [[ ! -f $sources/reims-vgpu/crates/reims-vgpu-c/include/reims_vgpu.h || ! -d $sources/metal2vulkan/crates ]]; then
    IDROID_GPU_SRC="$sources" bash "$repo/tools/gpu/scripts/gpu-sources.sh" reims-vgpu metal2vulkan
fi
RVG_COMMITTED_METALLIBS=1 ANDROID_NDK="$sdk/ndk/$ndk" IDROID_GPU_SRC="$sources" bash "$repo/tools/gpu/scripts/build-gpu.sh" lib bundle-ios
runtime="$repo/tools/gpu/build/gpu/dist"
compiler="$sdk/ndk/$ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android33-clang++"
mkdir -p "$output"
rm -f "$output"/*.so
"$compiler" -std=c++17 -O2 -g -Wall -Wextra -Werror -Wno-unused-parameter \
    -I "$sources/reims-vgpu/crates/reims-vgpu-c/include" \
    -I "$sources/reims-vgpu/crates/reims-vgpu-graphics/include" \
    -I "$sources/reims-vgpu/guest/kext/src" -I "$repo/tools/gpu/kernel" \
    "$repo/tools/gpu/gpu/host/gpu-host.cpp" -o "$output/libruntimegpu.so" \
    -L "$runtime/lib" -lreims_vgpu -lmediandk -lnativewindow -landroid -static-libstdc++ \
    -Wl,-rpath,'$ORIGIN'
cp "$runtime/lib/libreims_vgpu.so" "$output/"
cp "$runtime/bin/reims-vgpu-compile" "$output/libreims_vgpu_compile.so"
shopt -s nullglob
for file in "$gpu"/driver/*.so; do
    cp "$file" "$output/"
done

mkdir -p "$bundle_output"
rsync -a --delete "$repo/tools/gpu/build/gpu/bundle/reims-graphics.bundle/" "$bundle_output/"
