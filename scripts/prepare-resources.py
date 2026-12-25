#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""从固定版本苹果固件准备 APK 所需的系统根目录和 CarPlay 资源。"""

import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parent.parent
OS_IMAGE = '141-10327-223.dmg.aea'
CRYPTEX_IMAGE = '141-09773-235.dmg.aea'
DEVICE_TREE = 'DeviceTree.d27ap.im4p'
CARPLAY_PATHS = {
    'Applications/CarPlay.app': 'CarPlay.app',
    'usr/libexec/configd': 'configd',
    'System/Library/SystemConfiguration': 'SystemConfiguration',
    'System/Library/CoreServices/powerd.bundle': 'powerd.bundle',
}
CARPLAY_RESOURCES = ['System/Library/LocationBundles'] + [
    f'System/Library/PrivateFrameworks/{name}.framework' for name in (
        'CarPlayAssetUI', 'CarPlayUI', 'CarPlayUIServices', 'DashBoard',
        'ManagedConfiguration', 'MediaExperience', 'SFSymbols', 'SpringBoardHome', 'TextInputUI')]
CRYPTEX_LINKS = [
    'System/Library/Frameworks/WebKit.framework',
    'System/Library/PrivateFrameworks/WebKitLegacy.framework',
] + [f'System/Library/ExtensionKit/Extensions/{name}.appex' for name in (
    'GPUExtension', 'NetworkingExtension', 'WebContentExtension',
    'WebContentEnhancedSecurityExtension', 'WebContentCaptivePortalExtension')]


def run(*args):
    print('+ ' + ' '.join(map(str, args)), flush=True)
    subprocess.run([str(arg) for arg in args], check=True)


def prepare(images, staging, fwprep):
    manifest = plistlib.loads((images / 'BuildManifest.plist').read_bytes())
    if manifest['ProductBuildVersion'] != '24B156' or 'iPhone14,7' not in manifest['SupportedProductTypes']:
        raise ValueError('需要 iPhone14,7 / 24B156 的固件镜像')
    for name in (OS_IMAGE, CRYPTEX_IMAGE, DEVICE_TREE):
        if not (images / name).is_file():
            raise FileNotFoundError(f'缺少固件镜像：{images / name}')
    root = staging / 'firmware/root'
    cryptex = root / 'System/Cryptexes/OS'
    carplay = staging / 'carplay'
    run(fwprep, 'extract', '-paths', REPO / 'scripts/firmware/os-paths.txt', images / OS_IMAGE, root)
    run(fwprep, 'extract', '-paths', REPO / 'scripts/firmware/cryptex-paths.txt',
        images / CRYPTEX_IMAGE, cryptex)
    for relative in CRYPTEX_LINKS:
        link = root / relative
        link.parent.mkdir(parents=True, exist_ok=True)
        link.symlink_to(os.path.relpath(cryptex / relative, link.parent))
    run(fwprep, 'cache', cryptex / 'System/Library/Caches/com.apple.dyld')
    run(fwprep, 'registry', '-root', root, images / DEVICE_TREE)
    for source, destination in CARPLAY_PATHS.items():
        target = carplay / destination
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(root / source, target)
    for relative in CARPLAY_RESOURCES:
        target = carplay / 'resources' / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(root / relative, target)
    # 正式目录只在两个卷、缓存和设备注册表均准备成功后接收产物。
    return root, carplay


def publish(staging, output, replace):
    destinations = ('firmware/root', 'carplay')
    for name in destinations:
        if (output / name).exists() and not replace:
            raise FileExistsError(f'{output / name} 已存在；使用 --replace 重新准备并替换')
    for name in destinations:
        target = output / name
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists():
            shutil.rmtree(target)
        shutil.move(staging / name, target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=REPO / 'local',
                        help='资源输出父目录（默认 local）')
    parser.add_argument('--replace', action='store_true', help='成功后替换已有固件根目录和 CarPlay 资源')
    source = parser.add_mutually_exclusive_group()
    source.add_argument('--ipsw', type=Path, help='使用本地同版 IPSW')
    source.add_argument('--url', help='指定同版 IPSW 下载地址')
    source.add_argument('--images', type=Path, help='使用已提取的镜像目录，需含 BuildManifest.plist')
    args = parser.parse_args()
    output = args.output.resolve()
    try:
        for name in ('firmware/root', 'carplay'):
            if (output / name).exists() and not args.replace:
                raise FileExistsError(f'{output / name} 已存在；使用 --replace 重新准备并替换')
        run(REPO / 'scripts/build-fwprep.sh', 'host')
        images = args.images.resolve() if args.images else output / 'firmware/downloads'
        if not args.images:
            command = [sys.executable, REPO / 'scripts/download-firmware.py', '--output', images]
            if args.ipsw:
                command.extend(['--ipsw', args.ipsw.resolve()])
            elif args.url:
                command.extend(['--url', args.url])
            run(*command)
        # 临时目录与正式目录位于同一输出文件系统，完成后直接移动大缓存。
        output.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.prepare-resources-', dir=output) as temporary:
            staging = Path(temporary)
            prepare(images, staging, REPO / 'build/host/fwprep')
            publish(staging, output, args.replace)
        print(f'资源已准备：{output / "firmware/root"}、{output / "carplay"}')
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f'资源准备失败：{error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
