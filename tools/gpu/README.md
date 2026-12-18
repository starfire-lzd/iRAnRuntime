# Android GPU bridge

The native iOS Metal path uses reims-vgpu's guest bundle, the ikernel GPU protocol,
and an Android `gpu-host` backed by metal2vulkan. This directory contains iDroid's
host, protocol headers, SDK compatibility declarations, pinned upstream revisions,
and patch series. Third-party checkouts and build products stay outside Git.
The metal2vulkan series includes the disposable depth/stencil attachment fix used
by the K70 AMap session (patch 0045).

## Build

Run from this directory with Android NDK 29, Rust/rustup, and an iOS SDK available:

```sh
export ANDROID_NDK=/path/to/android-ndk
scripts/gpu-sources.sh
(cd work/src/reims-vgpu && rustup target add aarch64-linux-android)
scripts/build-gpu.sh lib bundle host driver
```

The driver build needs Meson, CMake, flex, bison, glslangValidator and Python's
mako, packaging and pyyaml. It builds Mesa Turnip and libadrenotools from the
revisions in `gpu/sources.lock`. `TURNIP=/path/libvulkan_freedreno.so` with
`TURNIP_NOTICES=/path/notices` can supply a separately built driver.
On a Mac without a working Metal compiler, `RVG_COMMITTED_METALLIBS=1` selects
upstream's committed shader products for the host library build.

Outputs under `build/gpu`:

- `host/bin/gpu-host`, `host/bin/reims-vgpu-compile`, `host/lib/libreims_vgpu.so`
- `driver/`: Turnip, loader shim and libadrenotools
- `bundle/reims-graphics.bundle`: guest driver, installed in the prepared root's
  `/System/Library/Extensions/`

Deploy the host directory and driver directory into a private runtime directory.
Start the host with `LD_LIBRARY_PATH=RUNTIME/lib RUNTIME/bin/gpu-host --driver
RUNTIME/driver @androidruntime-amap`, then pass `--gpu @androidruntime-amap
--gpu-only AMapiPhone` to ikernel. Give each simultaneous runtime its own socket,
root, scratch directory and panel port. Host and guest bundle must come from the
same patched reims-vgpu source tree.

## Existing K70 package

The working shell deployment is `/data/local/tmp/iosruntime-ikernel/render/gpu`
(`bin`, `lib`, `driver`). The live host uses `@iosruntime-amap-map`; its guest root
is `/data/local/tmp/iosruntime-backboard.92bPgp/root`. These are local deployment
artifacts, not repository inputs. An isolated deployment can copy that complete
GPU directory and the guest bundle from the prepared root; it must start on a
new socket. Firmware and downloaded driver binaries are not stored here.

Sources originate in iDroid's `gpu/`, `scripts/build-gpu.sh`,
`scripts/gpu-sources.sh`, `scripts/source-terms.py`, `kernel/gpu_link.h` and
`kernel/display_link.h`. Source license notices are retained.
