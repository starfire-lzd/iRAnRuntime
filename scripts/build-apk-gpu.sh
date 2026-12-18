#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
sdk=$1
ndk=$2
sources=$3
output=$4
repo=$(cd "$(dirname "$0")/.." && pwd)
gpu="$repo/local/gpu"
if [[ ! -f $sources/reims-vgpu/crates/reims-vgpu-c/include/reims_vgpu.h ]]; then
    IDROID_GPU_SRC="$sources" bash "$repo/tools/gpu/scripts/gpu-sources.sh" reims-vgpu
fi
RVG_COMMITTED_METALLIBS=1 ANDROID_NDK="$sdk/ndk/$ndk" IDROID_GPU_SRC="$sources" bash "$repo/tools/gpu/scripts/build-gpu.sh" lib
runtime="$repo/tools/gpu/build/gpu/dist"
compiler="$sdk/ndk/$ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android33-clang++"
mkdir -p "$output"
"$compiler" -std=c++17 -O2 -g -Wall -Wextra -Werror -Wno-unused-parameter \
    -I "$sources/reims-vgpu/crates/reims-vgpu-c/include" \
    -I "$sources/reims-vgpu/crates/reims-vgpu-graphics/include" \
    -I "$sources/reims-vgpu/guest/kext/src" -I "$repo/tools/gpu/kernel" \
    "$repo/tools/gpu/gpu/host/gpu-host.cpp" -o "$output/libamapgpu.so" \
    -L "$runtime/lib" -lreims_vgpu -lmediandk -lnativewindow -landroid -static-libstdc++ \
    -Wl,-rpath,'$ORIGIN'
cp "$runtime/lib/libreims_vgpu.so" "$output/"
cp "$runtime/bin/reims-vgpu-compile" "$output/libreims_vgpu_compile.so"
for file in libidroid_vulkan.so libmain_hook.so libhook_impl.so libfile_redirect_hook.so libgsl_alloc_hook.so libvulkan_freedreno.so; do
    cp "$gpu/driver/$file" "$output/$file"
done
