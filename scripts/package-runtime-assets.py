#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Package the private firmware and AMap as incrementally installed APK assets."""
import gzip
import importlib.util
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
from uuid import UUID

def asset_path(relative):
    return '/'.join('f-' + part for part in relative.split('/')) + '.rtd'


def package_files(sources, output):
    manifest = output / 'runtime-manifest.json'
    previous = json.loads(manifest.read_text()) if manifest.exists() else {}
    entries = {}
    compressed = 0
    for relative, source in sorted(sources.items()):
        info = source.lstat()
        entry = {'mode': stat.S_IMODE(info.st_mode), 'mtime': info.st_mtime_ns}
        if (relative.startswith('private/var/') and not relative.startswith('private/var/containers/Bundle/')) or relative.startswith('private/etc/'):
            entry['seed'] = True
        if source.is_symlink(): entry.update(kind='link', target=os.readlink(source))
        elif source.is_dir(): entry.update(kind='directory')
        else:
            entry.update(kind='file', size=info.st_size)
            asset = output / 'runtime-files' / asset_path(relative)
            if previous.get(relative) != entry or not asset.exists():
                asset.parent.mkdir(parents=True, exist_ok=True)
                temporary = asset.with_suffix('.tmp')
                with source.open('rb') as src, temporary.open('wb') as raw:
                    with gzip.GzipFile(filename='', fileobj=raw, mode='wb', compresslevel=1, mtime=0) as dst:
                        shutil.copyfileobj(src, dst, 1024 * 1024)
                temporary.replace(asset)
                compressed += 1
        entries[relative] = entry
    for relative, entry in previous.items():
        if relative not in entries and entry['kind'] == 'file':
            (output / 'runtime-files' / asset_path(relative)).unlink(missing_ok=True)
    text = json.dumps(entries, ensure_ascii=False, sort_keys=True, separators=(',', ':'))
    if not manifest.exists() or manifest.read_text() != text: manifest.write_text(text)
    print(f'Runtime assets: {len(entries)} entries, {compressed} files refreshed', flush=True)


def main():
    repo = Path(__file__).resolve().parents[1]
    firmware, services, output, staging = map(Path, sys.argv[1:5])
    output.mkdir(parents=True, exist_ok=True)
    staging.mkdir(parents=True, exist_ok=True)
    subprocess.run(['sh', str(repo / 'guest/runtime-webkit/prepare-data.sh'), str(staging), '0'], check=True)
    for name, target in {'etc': 'private/etc', 'var': 'private/var', 'tmp': 'private/var/tmp'}.items():
        link = staging / name
        if not link.is_symlink(): link.symlink_to(target)
    # Stable containers keep application Data across clean builds and APK updates.
    spec = importlib.util.spec_from_file_location('runtime_ipa', repo / 'tools/ikernel/ipa.py')
    ipa = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ipa)
    ids = iter([UUID('AB095995-2A05-43D9-96D3-B91AF1BC9A01'), UUID('AB095995-2A05-43D9-96D3-B91AF1BC9A02')])
    ipa.uuid4 = lambda: next(ids)
    archive = Path(sys.argv[5]) if len(sys.argv) > 5 else repo / 'local/apps/amap.ipa'
    archive_info = archive.stat()
    archive_state = {'size': archive_info.st_size, 'mtime': archive_info.st_mtime_ns}
    state_file = staging / 'ipa-input.json'
    launch_file = staging / 'launch.json'
    if not state_file.exists() or json.loads(state_file.read_text()) != archive_state:
        bundles = staging / 'private/var/containers/Bundle/Application'
        if bundles.exists(): shutil.rmtree(bundles)
        launch = ipa.stage(staging, archive, None)
        launch_file.write_text(json.dumps(launch))
        state_file.write_text(json.dumps(archive_state))
    shutil.copyfile(firmware / 'System/Library/xpc/launchd.plist', staging / 'launchd.plist')
    (staging / 'idroid-dns').touch()
    # CoreAnimation's HDRProcessor looks for this framework directory during GPU
    # startup; the firmware omits it, so backboardd aborts without it.
    hdr = staging / 'System/Library/PrivateFrameworks/HDRProcessing.framework'
    hdr.mkdir(parents=True, exist_ok=True)
    source_file = staging / 'launch.c'
    previous_source = source_file.read_text() if source_file.exists() else None
    subprocess.run([sys.executable, str(repo / 'scripts/generate-amap-launcher.py'), str(staging),
                    '1', '1', '1', 'app', '--default-shell'], check=True)
    launcher = staging / 'usr/local/bin/launch-backboard'
    launcher.parent.mkdir(parents=True, exist_ok=True)
    if not launcher.exists() or source_file.read_text() != previous_source:
        subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64e-apple-ios16.0',
                        str(staging / 'launch.c'), '-o', str(launcher)], check=True)
        subprocess.run(['codesign', '--force', '--sign', '-', str(launcher)], check=True)

    sources = {}
    def add_tree(root, prefix=''):
        for base, directories, files in os.walk(root):
            for name in directories + files:
                path = Path(base) / name
                sources[(Path(prefix) / path.relative_to(root)).as_posix()] = path
    add_tree(firmware)
    sources['System/Library/PrivateFrameworks/HDRProcessing.framework'] = hdr
    for name in ('etc', 'var', 'tmp'): sources[name] = staging / name
    for directory in ('private', 'usr'):
        if (staging / directory).exists(): add_tree(staging / directory, directory)
    for source, destination in {
        'RuntimeManager': 'usr/local/bin/runtime-manager', 'RuntimeTrust': 'usr/local/bin/runtime-trustd',
        'runtime-scene-host': 'usr/local/bin/runtime-scene-host',
        'runtime-board-xpc': 'usr/local/bin/runtime-board-xpc', 'idroid-dns': 'usr/local/bin/idroid-dns',
        'MobileGestaltHelper': 'usr/libexec/MobileGestaltHelper',
        'libRuntimeLocation.dylib': 'usr/local/lib/libRuntimeLocation.dylib',
    }.items(): sources[destination] = services / source
    add_tree(services / 'reims-graphics.bundle', 'System/Library/Extensions/reims-graphics.bundle')
    package_files(sources, output)


if __name__ == "__main__":
    main()
