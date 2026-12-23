#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Package a local .app directory as a Payload-compatible IPA."""
import argparse
import plistlib
from pathlib import Path
import stat
import sys
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

def add_tree(archive, base, relative, executable_name):
    if not base.is_dir() or base.is_symlink():
        raise ValueError(f'Invalid application directory: {base}')
    for path in sorted(base.rglob('*')):
        name = path.relative_to(base)
        arcname = (Path(relative) / name).as_posix()
        info = ZipInfo(arcname)
        if path.is_symlink():
            info.create_system = 3
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(info, path.readlink().as_posix())
        elif path.is_dir():
            info.filename = arcname.rstrip('/') + '/'
            info.external_attr = (stat.S_IFDIR | 0o755) << 16
            archive.writestr(info, b'')
        else:
            mode = path.stat().st_mode
            executable = bool(mode & 0o111) or name.as_posix() == executable_name or name.name == executable_name
            info.create_system = 3
            info.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
            info.compress_type = ZIP_DEFLATED
            data = path.read_bytes()
            if name.name == 'Info.plist' and name.parent == Path('.'):
                try:
                    plist = plistlib.loads(data)
                except Exception:
                    plist = None
                if isinstance(plist, dict) and plist.get('CFBundleIdentifier') == 'com.apple.CarPlayApp':
                    changed = False
                    for key in ('NSLocationWhenInUseUsageDescription', 'NSLocationAlwaysAndWhenInUseUsageDescription'):
                        if key not in plist:
                            plist[key] = 'CarPlay uses location for the map and weather widgets.'
                            changed = True
                    if changed:
                        data = plistlib.dumps(plist, fmt=plistlib.FMT_BINARY, sort_keys=False)
            archive.writestr(info, data)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path, help='local .app bundle')
    parser.add_argument('out', type=Path, help='output IPA path')
    args = parser.parse_args()
    app = args.app.resolve()
    if app.suffix != '.app':
        parser.error('application bundle must end in .app')
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(args.out, 'w') as archive:
        add_tree(archive, app, f'Payload/{app.name}', app.name[:-4])
    print(args.out)

if __name__ == '__main__':
    main()
