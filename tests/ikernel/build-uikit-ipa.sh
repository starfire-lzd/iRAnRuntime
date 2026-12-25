#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
mode=${1:-scene}
case "$mode" in scene|legacy|local-scene|multi|multi-services|navigation|catalog|board|text-input) ;; *) echo "Usage: $0 [scene|legacy|local-scene|multi|multi-services|navigation|catalog|board|text-input] [OUTPUT_IPA]" >&2; exit 2 ;; esac
if [[ $mode == multi-services ]]; then
    output=${2:-"$here/../../build/acceptance/RuntimeServices.ipa"}
elif [[ $mode == multi ]]; then
    output=${2:-"$here/../../build/acceptance/RuntimeMulti.ipa"}
else
    output=${2:-"$here/../../build/ikernel-validation/uikit-$mode.ipa"}
fi
python3 - "$here" "$mode" "$output" <<'PY'
from pathlib import Path
import plistlib
import os
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile

here, mode, output = sys.argv[1:]
output = Path(output)
output.parent.mkdir(parents=True, exist_ok=True)
with TemporaryDirectory() as stage:
    root = Path(stage)
    multi = mode in ("multi", "multi-services")
    name = "BoardProbe" if mode == "board" else "CatalogProbe" if mode == "catalog" else "TextProbe" if mode == "text-input" else "RuntimeServices" if mode == "multi-services" else "RuntimeMulti" if multi else "UIKitProbe"
    app = root / "Payload" / (name + ".app")
    app.mkdir(parents=True)
    info = {
        "CFBundleIdentifier": "dev.iosruntime.probe.services" if mode == "multi-services" else "dev.iosruntime.probe.multi" if multi else f"dev.iosruntime.ikernel.uikit.{mode}",
        "CFBundleExecutable": name,
        "CFBundlePackageType": "APPL",
        "CFBundleName": name,
        "CFBundleVersion": os.environ.get("UIKIT_PROBE_BUILD", "1"),
        "CFBundleShortVersionString": os.environ.get("UIKIT_PROBE_VERSION", "1.0"),
        "LSRequiresIPhoneOS": True,
    }
    info["CFBundleIdentifier"] = os.environ.get("UIKIT_PROBE_BUNDLE_IDENTIFIER", info["CFBundleIdentifier"])
    if mode == "board":
        info["UIBackgroundModes"] = ["location"]
        if os.environ.get("BOARD_HARDWARE") == "1":
            info.update(CFBundleSupportedPlatforms=["iPhoneOS"], DTPlatformName="iphoneos", MinimumOSVersion="16.0")
            info["UIBackgroundModes"] += ["audio", "bluetooth-central", "external-accessory", "voip", "workout-processing"]
            info["NSMicrophoneUsageDescription"] = "短时采集麦克风用于录音输入与本机通话回环，不写入文件"
            info["NSBluetoothAlwaysUsageDescription"] = "验证蓝牙后台执行资格"
            info["NSMotionUsageDescription"] = "验证运动授权与后台资格"
        info["NSLocationWhenInUseUsageDescription"] = "验证后台定位断言，不记录坐标"
    if mode != "legacy":
        info["UIApplicationSceneManifest"] = {
            "UIApplicationSupportsMultipleScenes": multi,
            "UISceneConfigurations": {
                "UIWindowSceneSessionRoleApplication": [{
                    "UISceneConfigurationName": "RuntimeMulti" if multi else "Probe",
                    "UISceneDelegateClassName": "MultiSceneDelegate" if multi else "ProbeSceneDelegate",
                }],
            },
        }
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    program = app / name
    sources = [f"{here}/uikit-multi.m" if multi else f"{here}/uikit.m"]
    if mode in ("navigation", "text-input"): sources = [f"{here}/uikit-{mode}.m"]
    if mode == "text-input": sources += ["-framework", "WebKit"]
    if mode == "board": sources = [f"{here}/uikit-board.m", "-framework", "CoreLocation"]
    if mode == "board" and os.environ.get("BOARD_HARDWARE") == "1":
        sources += ["-DBOARD_HARDWARE", "-framework", "CoreMotion", "-framework", "AVFoundation", "-Wl,-needed_framework,Social"]
        subprocess.run(["bash", f"{here}/build-board-extension.sh", app / "PlugIns/BoardShare.appex",
                        info["CFBundleIdentifier"] + ".share"], check=True)
    if multi: sources += ["-Wno-deprecated-declarations"]
    if mode == "catalog": sources = ["-DCATALOG_PROBE", f"{here}/uikit-navigation.m"]
    if mode == "multi-services":
        sources += ["-DRUNTIME_SERVICE_PROBE", f"{here}/uikit-services.m"]
        (root / "root.cnf").write_text("[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=Runtime Services Test CA\n[ext]\nbasicConstraints=critical,CA:true\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n")
        (root / "leaf.cnf").write_text("basicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:runtime-probe.invalid\n")
        def openssl(*args):
            subprocess.run(["openssl", *map(str, args)], check=True, capture_output=True)
        openssl("req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "3650",
                "-config", root / "root.cnf", "-keyout", root / "root.key", "-out", root / "root.pem")
        openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-sha256", "-subj", "/CN=runtime-probe.invalid",
                "-keyout", root / "leaf.key", "-out", root / "leaf.csr")
        openssl("x509", "-req", "-in", root / "leaf.csr", "-CA", root / "root.pem", "-CAkey", root / "root.key",
                "-set_serial", "2", "-days", "3650", "-sha256", "-extfile", root / "leaf.cnf", "-out", root / "leaf.pem")
        for certificate in ("root", "leaf"):
            openssl("x509", "-in", root / (certificate + ".pem"), "-outform", "DER",
                    "-out", app / ("probe-" + certificate + ".der"))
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
