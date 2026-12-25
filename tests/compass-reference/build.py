#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""构建公开 CoreLocation/CoreMotion 罗盘采集应用。"""
import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import zipfile


def app_info(bundle_id):
    return {
        "CFBundleIdentifier": bundle_id,
        "CFBundleExecutable": "CompassReference",
        "CFBundleName": "罗盘标定采集",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0",
        "LSRequiresIPhoneOS": True,
        "MinimumOSVersion": "16.0",
        "UIDeviceFamily": [1],
        "NSLocationWhenInUseUsageDescription": "采集罗盘公开航向与校准提示，用于设备行为对照",
        "NSMotionUsageDescription": "采集磁力计公开字段，用于罗盘标定对照",
        "UIFileSharingEnabled": True,
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=Path("build/motion/CompassReference.ipa"))
    parser.add_argument("--bundle-id", default="dev.iosruntime.probe.compass")
    parser.add_argument("--sign-identity", default="-")
    parser.add_argument("--provisioning-profile", type=Path)
    args = parser.parse_args()
    if args.sign_identity != "-" and not args.provisioning_profile:
        parser.error("iPhone 签名需要 --provisioning-profile")
    if args.sign_identity == "-" and args.provisioning_profile:
        parser.error("使用 provisioning profile 时需要 --sign-identity")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent) as temporary:
        root = Path(temporary)
        app = root / "Payload/CompassReference.app"
        app.mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps(app_info(args.bundle_id)))
        command = ["xcrun", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios16.0",
                   "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-Wno-deprecated-declarations",
                   "-framework", "UIKit", "-framework", "CoreGraphics",
                   "-framework", "CoreLocation", "-framework", "CoreMotion",
                   str(Path(__file__).with_name("main.m")), "-o", str(app / "CompassReference")]
        subprocess.run(command, check=True)
        signing = ["codesign", "--force", "--sign", args.sign_identity]
        if args.provisioning_profile:
            profile = subprocess.run(["security", "cms", "-D", "-i", str(args.provisioning_profile)],
                                     check=True, capture_output=True)
            entitlements = plistlib.loads(profile.stdout)["Entitlements"]
            app_identifier = entitlements["application-identifier"]
            prefix = app_identifier.split(".", 1)[0]
            suffix = app_identifier.split(".", 1)[1]
            if suffix != args.bundle_id and not (suffix.endswith("*") and args.bundle_id.startswith(suffix[:-1])):
                parser.error("provisioning profile 与 --bundle-id 不匹配")
            entitlements["application-identifier"] = prefix + "." + args.bundle_id
            path = root / "entitlements.plist"
            path.write_bytes(plistlib.dumps(entitlements))
            shutil.copyfile(args.provisioning_profile, app / "embedded.mobileprovision")
            signing += ["--entitlements", str(path)]
        subprocess.run([*signing, str(app)], check=True)
        with zipfile.ZipFile(args.output, "w", zipfile.ZIP_DEFLATED) as archive:
            for path in sorted(app.rglob("*")):
                if path.is_file():
                    archive.write(path, path.relative_to(root))
    print(args.output.resolve())


if __name__ == "__main__":
    main()
