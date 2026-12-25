#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""下载项目固定版本的 IPSW，并提取 fwprep 使用的镜像。"""

import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import zipfile

DEVICE = 'iPhone14,7'
BUILD = '24B156'
FIRMWARE_URL = ('https://updates.cdn-apple.com/2026FallFCS/'
                'c88fcdd7-5c0b-4f57-81f3-42fc081327fc/'
                'iPhone14,7_27.2.1_24B156_Restore.ipsw')
MEMBERS = (
    'BuildManifest.plist',
    '141-10327-223.dmg.aea',
    '141-09773-235.dmg.aea',
    'Firmware/all_flash/DeviceTree.d27ap.im4p',
)
REPO = Path(__file__).resolve().parent.parent


def extract_members(archive, destination):
    with zipfile.ZipFile(archive) as ipsw:
        # 在写入前确认是项目支持的镜像集合，避免混入其他固件版本。
        for member in MEMBERS:
            ipsw.getinfo(member)
        manifest = plistlib.loads(ipsw.read('BuildManifest.plist'))
        if manifest['ProductBuildVersion'] != BUILD or DEVICE not in manifest['SupportedProductTypes']:
            raise ValueError(f'需要 {DEVICE} / {BUILD} 的 IPSW')
        destination.mkdir(parents=True, exist_ok=True)
        for member in MEMBERS:
            target = destination / Path(member).name
            info = ipsw.getinfo(member)
            if target.is_file() and target.stat().st_size == info.file_size:
                print(f'已有：{target}', flush=True)
                continue
            partial = target.with_name(target.name + '.part')
            print(f'提取：{member}', flush=True)
            with ipsw.open(member) as source, partial.open('wb') as output:
                shutil.copyfileobj(source, output, length=1024 * 1024)
            partial.replace(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=REPO / 'local/firmware/downloads',
                        help='下载和镜像目录（默认 local/firmware/downloads）')
    source = parser.add_mutually_exclusive_group()
    source.add_argument('--url', help='同版 IPSW 地址；默认使用固定的苹果官方下载地址')
    source.add_argument('--ipsw', type=Path, help='使用已有 IPSW，跳过网络下载')
    args = parser.parse_args()
    try:
        if args.ipsw:
            archive = args.ipsw.resolve()
        else:
            args.output.mkdir(parents=True, exist_ok=True)
            archive = args.output / f'{DEVICE}_{BUILD}_Restore.ipsw'
            if not archive.is_file():
                partial = archive.with_suffix('.ipsw.part')
                url = args.url or FIRMWARE_URL
                print(f'下载 {DEVICE} / {BUILD}：{url}', flush=True)
                subprocess.run(['curl', '--fail', '--location', '--retry', '3',
                                '--continue-at', '-', '--output', str(partial), url], check=True)
                # 下载完成后才采用正式文件名；中断时下次继续 .part。
                with zipfile.ZipFile(partial) as ipsw:
                    for member in MEMBERS:
                        ipsw.getinfo(member)
                partial.replace(archive)
        extract_members(archive, args.output)
        print(f'固件镜像已就绪：{args.output.resolve()}')
        print('运行 python3 scripts/prepare-resources.py 可继续准备 APK 所需资源。')
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print(f'固件下载失败：{error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
