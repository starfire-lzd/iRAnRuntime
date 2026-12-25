#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
output=${1:-"$here/../../build/rb-followup/step6/extension/BoardShare.appex"}
identifier=${2:-dev.iosruntime.ikernel.uikit.board.share}
mkdir -p "$output"
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -fobjc-arc -fapplication-extension \
    -Wall -Wextra -Werror -framework UIKit -framework Foundation -Wl,-needed_framework,Social \
    -Wl,-e,_NSExtensionMain -Wl,-rpath,@executable_path/Frameworks \
    "$here/board-share.m" -o "$output/BoardShare"
python3 - "$output/Info.plist" "$identifier" <<'PY'
import plistlib
import sys
from pathlib import Path
Path(sys.argv[1]).write_bytes(plistlib.dumps({
    'CFBundleIdentifier': sys.argv[2],
    'CFBundleExecutable': 'BoardShare',
    'CFBundleSupportedPlatforms': ['iPhoneOS'],
    'DTPlatformName': 'iphoneos',
    'MinimumOSVersion': '16.0',
    'CFBundlePackageType': 'XPC!',
    'CFBundleName': 'BoardShare',
    'CFBundleVersion': '1',
    'CFBundleShortVersionString': '1.0',
    'NSExtension': {
        'NSExtensionPointIdentifier': 'com.apple.share-services',
        'NSExtensionPrincipalClass': 'BoardShareViewController',
        'NSExtensionAttributes': {'NSExtensionActivationRule': {'NSExtensionActivationSupportsText': True}},
    },
}))
PY
codesign --force --sign - "$output"
printf '%s\n' "$output"
