#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Package the private firmware and AMap as incrementally installed APK assets."""
import gzip
import importlib.util
import json
import os
import plistlib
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
        # Account databases and the application catalog belong to the APK.
        # Preferences and writable containers are initialized only once.
        if relative.startswith(('private/var/', 'private/etc/')) and not (
                relative.startswith('private/var/containers/Bundle/') or relative in {
                    'private/etc/passwd', 'private/etc/master.passwd', 'private/etc/group',
                    'private/var/tmp/runtime-applications.plist'}):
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
    def build_launcher(work, name, mode):
        source = work / 'launch.c'
        previous = source.read_bytes() if source.exists() else None
        subprocess.run([sys.executable, str(repo / 'scripts/generate-amap-launcher.py'), str(work),
                        '1', '1', '1', 'app', '--default-shell', mode],
                       env=dict(os.environ, IOSRUNTIME_WIRELESS_DISPLAY='1'), check=True)
        launcher = staging / 'usr/local/bin' / name
        launcher.parent.mkdir(parents=True, exist_ok=True)
        if not launcher.exists() or source.read_bytes() != previous:
            subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64e-apple-ios16.0',
                            str(source), '-o', str(launcher)], check=True)
            subprocess.run(['codesign', '--force', '--sign', '-', str(launcher)], check=True)

    build_launcher(staging, 'launch-backboard', 'amap')
    wireless = staging / 'wireless'
    wireless.mkdir(exist_ok=True)
    desktop = repo / 'local/carplay'
    packed = wireless / 'desktop.ipa'
    subprocess.run([sys.executable, str(repo / 'tools/ikernel/pack-app.py'),
                    str(desktop / 'CarPlay.app'), str(packed)], check=True)
    desktop_root = wireless / 'root'
    if desktop_root.exists():
        shutil.rmtree(desktop_root)
    ids = iter([UUID('AB095995-2A05-43D9-96D3-B91AF1BC9B01'), UUID('AB095995-2A05-43D9-96D3-B91AF1BC9B02')])
    primary = ipa.stage(desktop_root, packed, allow_arm64e=True, merge_scene=True)
    (wireless / 'launch.json').write_text(json.dumps(primary))
    shutil.copyfile(launch_file, wireless / 'extra-launch-0.json')
    shutil.copyfile(staging / 'launchd.plist', wireless / 'launchd.plist')
    for name, path in {
        'bundle': staging,
        'installd': firmware / 'usr/libexec/installd',
        'iconservicesagent': firmware / 'System/Library/CoreServices/iconservicesagent',
        **{name: services / name for name in ('idroid-dns', 'libRuntimeVideo.dylib',
                                              'runtime-acc-transport', 'runtime-ea-consumer')}
    }.items():
        link = wireless / name
        link.unlink(missing_ok=True)
        link.symlink_to(path.resolve(strict=True))
    build_launcher(wireless, 'launch-wireless', 'carplay-desktop')
    fwprep = repo / 'build/host/fwprep'
    subprocess.run([fwprep, 'wifi', '-root', staging], check=True)
    subprocess.run([fwprep, 'locale', '-root', staging, '-languages', 'zh-Hans-CN,en',
                    '-locale', 'zh_CN'], check=True)
    for path in ('db/iconservices/Library/Caches', 'db/iconservices/Library/Preferences',
                 'installd/Library/Caches', 'run', 'Managed Preferences/mobile'):
        (staging / 'private/var' / path).mkdir(parents=True, exist_ok=True)
    shutil.copyfile(staging / 'private/var/mobile/Library/Preferences/.GlobalPreferences.plist',
                    staging / 'private/var/db/iconservices/Library/Preferences/.GlobalPreferences.plist')
    sc = staging / 'Library/Preferences/SystemConfiguration'
    sc.parent.mkdir(parents=True, exist_ok=True)
    if not sc.is_symlink():
        sc.symlink_to('../../private/var/preferences/SystemConfiguration')

    audio = staging / 'com.apple.audiomxd.plist'
    if not audio.exists():
        audio.write_bytes(plistlib.dumps({'Audio/Video': 'SystemSoundsAndHaptics~Default'}))
    sources = {}
    def add_tree(root, prefix=''):
        for base, directories, files in os.walk(root):
            for name in directories + files:
                path = Path(base) / name
                sources[(Path(prefix) / path.relative_to(root)).as_posix()] = path
    add_tree(firmware)
    add_tree(desktop / 'resources')
    add_tree(desktop_root)
    add_tree(desktop / 'SystemConfiguration', 'System/Library/SystemConfiguration')
    add_tree(desktop / 'powerd.bundle', 'System/Library/CoreServices/powerd.bundle')
    sources['usr/libexec/configd'] = desktop / 'configd'
    sources['Library/Preferences/SystemConfiguration'] = sc
    sources['private/var/tmp/runtime-applications.plist'] = wireless / 'applications.plist'
    render = repo / 'guest/runtime-render'
    sources['System/Library/BackBoard/EventProcessorConfiguration.plist'] = render / 'EventProcessorConfiguration.plist'
    sources['private/var/Managed Preferences/mobile/com.apple.springboard.plist'] = render / 'com.apple.springboard.plist'
    for name in ('com.apple.purplebuddy.plist', 'com.apple.assistant.support.plist'):
        sources['private/var/mobile/Library/Preferences/' + name] = render / name
    sources['usr/local/libexec/runtime-ea-consumer.app/Info.plist'] = repo / 'guest/runtime-ea-consumer/Info.plist'
    sources['System/Library/PrivateFrameworks/HDRProcessing.framework'] = hdr
    for name in ('etc', 'var', 'tmp'): sources[name] = staging / name
    for directory in ('private', 'usr'):
        if (staging / directory).exists(): add_tree(staging / directory, directory)
    for source, destination in {
        'runtime-installer': 'usr/local/bin/runtime-installer',
        'runtime-acc-transport': 'usr/local/bin/runtime-acc-transport',
        'runtime-ea-consumer': 'usr/local/libexec/runtime-ea-consumer.app/runtime-ea-consumer',
        'libRuntimeVideo.dylib': 'usr/local/lib/libRuntimeVideo.dylib',
        'RuntimeManager': 'usr/local/bin/runtime-manager', 'RuntimeTrust': 'usr/local/bin/runtime-trustd',
        'runtime-scene-host': 'usr/local/bin/runtime-scene-host',
        'runtime-board-xpc': 'usr/local/bin/runtime-board-xpc', 'idroid-dns': 'usr/local/bin/idroid-dns',
        'runtime-carplay': 'usr/local/bin/runtime-carplay',
        'MobileGestaltHelper': 'usr/libexec/MobileGestaltHelper',
        'libRuntimeLocation.dylib': 'usr/local/lib/libRuntimeLocation.dylib',
        'libRuntimeTouch.dylib': 'usr/local/lib/libRuntimeTouch.dylib',
        'libRuntimeCarPlayPairing.dylib': 'usr/local/lib/libRuntimeCarPlayPairing.dylib',
        'libRuntimeCarPlaySession.dylib': 'usr/local/lib/libRuntimeCarPlaySession.dylib',
        'libRuntimeCarPlayService.dylib': 'usr/local/lib/libRuntimeCarPlayService.dylib',
        'runtime-carplay-prompt': 'usr/local/bin/runtime-carplay-prompt',
    }.items(): sources[destination] = services / source
    add_tree(services / 'reims-graphics.bundle', 'System/Library/Extensions/reims-graphics.bundle')
    for folder in ('mobile/Library/Preferences', 'preferences'):
        sources[f'private/var/{folder}/com.apple.audiomxd.plist'] = audio
    for name in ('usr/libexec/audiomxd', 'usr/libexec/airplayd', 'usr/sbin/wifid', 'usr/libexec/carkitd'):
        if name not in sources:
            raise FileNotFoundError(f'Missing runtime firmware component: {name}')
    package_files(sources, output)


if __name__ == "__main__":
    main()
