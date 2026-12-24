#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""将独立探针的 IPA 暂存记录转为正式应用目录。"""
import argparse
import json
from pathlib import Path
import plistlib


def prepare(work):
    records = {}
    for metadata in [work / 'launch.json', *sorted(work.glob('extra-launch-*.json'))]:
        if not metadata.is_file():
            continue
        launch = json.loads(metadata.read_text())
        executable = Path(launch['app'])
        bundle = executable.parent
        # System applications and standalone binaries are supplied by the runtime.
        if not str(bundle).startswith('/private/var/containers/Bundle/Application/'):
            continue
        info_path = work / 'bundle' / str(bundle).lstrip('/') / 'Info.plist'
        info = plistlib.loads(info_path.read_bytes()) if info_path.is_file() else {}
        identifier = launch['bundle_id']
        records.setdefault(identifier, {
            'id': identifier,
            'name': info.get('CFBundleDisplayName') or info.get('CFBundleName') or executable.name,
            'version': str(info.get('CFBundleShortVersionString') or info.get('CFBundleVersion', '')),
            'path': str(bundle), 'container': launch['env']['HOME'],
            'executable': executable.name, 'bundle': bundle.name,
        })
    return list(records.values())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('work', type=Path)
    parser.add_argument('catalog', type=Path)
    args = parser.parse_args()
    args.catalog.parent.mkdir(parents=True, exist_ok=True)
    args.catalog.write_text(json.dumps(prepare(args.work), ensure_ascii=False))


if __name__ == '__main__':
    main()
