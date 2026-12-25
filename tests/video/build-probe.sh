#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/build/video/probe"
mkdir -p "$out"
export TMPDIR="$out"
python3 - "$out/providers.plist" <<'PY'
import pathlib, plistlib, sys
providers = plistlib.loads(pathlib.Path('guest/runtime-manager/providers.plist').read_bytes())
providers['Providers'].append(plistlib.loads(pathlib.Path('tests/video/provider.plist').read_bytes()))
pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(providers, sort_keys=False))
PY
./gradlew :app:buildRuntimeServices
cp -p app/build/generated/guest/assets/RuntimeServices "$out/runtime-services"
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O2 -Wall -Wextra -Werror -fobjc-arc \
    -framework Foundation -framework CoreVideo -framework CoreMedia -framework VideoToolbox \
    -framework ImageIO -framework CoreGraphics tests/ikernel/video-client.m -o "$out/video-client"
codesign --force --sign - "$out/video-client"
