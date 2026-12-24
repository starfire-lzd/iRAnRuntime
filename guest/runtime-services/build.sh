#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/runtime-services/runtime-services"}
mkdir -p "$(dirname "$output")"
. "$here/../xpc/prepare.sh" "$output" "$here/../xpc"
. "$here/../ipc/prepare.sh" "$output" "$here/../ipc"
objects=$(mktemp -d "$(dirname "$output")/services-objects.XXXXXX")
cleanup() {
    rm -rf "$objects"
    if [[ -n ${ipc_work:-} ]]; then rm -rf "$ipc_work"; fi
    if [[ -n ${xpc_work:-} ]]; then rm -rf "$xpc_work"; fi
}
trap cleanup EXIT
flags=(-target arm64e-apple-ios16.0 -O2 -Wall -Wextra -Werror -fblocks -DRUNTIME_BUILTIN_SERVICE)
xcrun --sdk iphoneos clang "${flags[@]}" -std=c17 -c "$here/dns/idroid-dns.c" -o "$objects/dns.o"
xcrun --sdk iphoneos clang "${flags[@]}" -std=c17 -c "$here/device.c" -o "$objects/device.o"
xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -c "$here/text-input/service.m" -o "$objects/text-input.o"
for source in main builtins; do
    xcrun --sdk iphoneos clang "${flags[@]}" -c "$here/$source.m" -o "$objects/$source.o"
done
xcrun --sdk iphoneos clang "${flags[@]}" -c "$here/trust/main.m" -o "$objects/trust.o"
xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -c "$here/board/service.m" -o "$objects/board.o"
xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -c "$here/mobilegestalt/service.m" -o "$objects/gestalt.o"
xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -c "$here/permissions/service.m" -o "$objects/permissions.o"
xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -DRUNTIME_PROMPT_EMBEDDED -c "$here/carplay-prompt/main.m" -o "$objects/prompt.o"
xcrun --sdk iphoneos clang "${flags[@]}" -std=c17 -c "$here/carplay-prompt/prompt-protocol.c" -o "$objects/prompt-protocol.o"
xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -c "$here/acc-transport/main.m" -o "$objects/acc.o"
xcrun --sdk iphoneos clang "${flags[@]}" -std=c17 -c "$here/motion/service.c" -o "$objects/motion.o"
xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -c "$here/motion/source.m" -o "$objects/motion-source.o"
xcrun --sdk iphoneos clang "${flags[@]}" -std=c17 -c "$here/../../app/src/main/cpp/kernel/hostlink/protocol.c" -o "$objects/hostlink.o"
xcrun --sdk iphoneos clang "${flags[@]}" -std=c17 -c "$here/board/execution.c" -o "$objects/execution.o"
for source in service source synchronous; do
    xcrun --sdk iphoneos clang "${flags[@]}" -fobjc-arc -c "$here/location/$source.m" -o "$objects/location-$source.o"
done
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 "$objects"/*.o "$xpc_library" "$ipc_library" \
    -framework Foundation -framework CoreFoundation -framework SystemConfiguration -framework CoreLocation -o "$output"
codesign --force --sign - --entitlements "$here/entitlements.plist" "$output"
