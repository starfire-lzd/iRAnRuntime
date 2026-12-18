#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
mode=${1:-scene}
case "$mode" in scene|legacy|local-scene) ;; *) echo "Usage: $0 [scene|legacy|local-scene] [OUTPUT_IPA]" >&2; exit 2 ;; esac
output=${2:-"$here/../../build/ikernel-validation/uikit-$mode.ipa"}
python3 - "$here" "$mode" "$output" <<'PY'
from pathlib import Path
import plistlib
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile

here, mode, output = sys.argv[1:]
output = Path(output)
output.parent.mkdir(parents=True, exist_ok=True)
with TemporaryDirectory() as stage:
    root = Path(stage)
    app = root / "Payload" / "UIKitProbe.app"
    app.mkdir(parents=True)
    info = {
        "CFBundleIdentifier": f"dev.iosruntime.ikernel.uikit.{mode}",
        "CFBundleExecutable": "UIKitProbe",
        "CFBundlePackageType": "APPL",
        "CFBundleName": "UIKitProbe",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0",
        "LSRequiresIPhoneOS": True,
    }
    if mode != "legacy":
        info["UIApplicationSceneManifest"] = {
            "UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {
                "UIWindowSceneSessionRoleApplication": [{
                    "UISceneConfigurationName": "Probe",
                    "UISceneDelegateClassName": "ProbeSceneDelegate",
                }],
            },
        }
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    program = app / "UIKitProbe"
    sources = [f"{here}/uikit.m"]
    if mode == "local-scene":
        sources += ["-DPROBE_LOCAL_SCENE", str(Path(here).parents[1] / "guest/application/scene.m")]
    subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios16.0",
                    "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-framework", "UIKit",
                    "-framework", "Foundation", "-framework", "IOSurface", "-framework", "QuartzCore",
                    "-framework", "CoreGraphics", *sources, "-o", str(program)], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
    with ZipFile(output, "w", ZIP_DEFLATED) as archive:
        for path in sorted(app.rglob("*")):
            if path.is_file():
                archive.write(path, path.relative_to(root))
print(output.resolve())
PY
