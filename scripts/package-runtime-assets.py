#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""将系统固件、服务和车载桌面打包为 APK 资源。"""
import gzip
import json
import os
import plistlib
from pathlib import Path
import shutil
import stat
import subprocess
import sys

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
        # System accounts are refreshed with the APK; application catalogs and
        # writable containers are initialized only once.
        if relative.startswith(('private/var/', 'private/etc/')) and relative not in {
                'private/var/Managed Preferences/mobile/com.apple.assistant.support.plist',
                'private/etc/passwd', 'private/etc/master.passwd', 'private/etc/group'}:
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


def expand_system_extensions(sources, firmware):
    prefix = 'System/Library/ExtensionKit/Extensions/'
    for relative, source in tuple(sources.items()):
        if not relative.startswith(prefix) or '/' in relative[len(prefix):] or not relative.endswith('.appex'):
            continue
        if not source.is_symlink():
            continue
        target = Path(os.readlink(source))
        directory = firmware / target.relative_to('/') if target.is_absolute() else source.parent / target
        directory = directory.resolve(strict=True)
        sources[relative] = directory
        for base, directories, files in os.walk(directory):
            for name in directories + files:
                path = Path(base) / name
                sources[(Path(relative) / path.relative_to(directory)).as_posix()] = path


def normalize_cryptex_layout(sources, staging):
    original = 'System/Cryptexes/OS'
    destination = 'private/preboot/Cryptexes/OS'
    source = sources.get(original)
    if source is None or source.is_symlink() or not source.is_dir():
        return
    # 固件 Cryptex 的实体内容属于 preboot 卷，系统卷保留访问链接。
    for relative in tuple(sources):
        if relative == original or relative.startswith(original + '/'):
            sources[destination + relative[len(original):]] = sources.pop(relative)
    for relative in ('private', 'private/preboot', 'private/preboot/Cryptexes'):
        if relative not in sources:
            directory = staging / relative
            directory.mkdir(parents=True, exist_ok=True)
            directory.chmod(0o755)
            sources[relative] = directory
    link = staging / original
    link.parent.mkdir(parents=True, exist_ok=True)
    if not link.is_symlink():
        link.symlink_to('../../private/preboot/Cryptexes/OS')
    sources[original] = link


def add_browser_engine_metadata(sources, staging):
    framework = 'System/Library/Frameworks/BrowserEngineKit.framework'
    metadata = framework + '/Info.plist'
    if metadata in sources:
        return
    prefix = 'System/Library/ExtensionKit/Extensions/'
    points = set()
    platform = {}
    for relative, source in sorted(sources.items()):
        if not relative.startswith(prefix) or not relative.endswith('.appex/Info.plist'):
            continue
        info = plistlib.loads(source.read_bytes())
        point = info.get('EXAppExtensionAttributes', {}).get('EXExtensionPointIdentifier', '')
        if point.startswith('com.apple.web-browser-engine.'):
            points.add(point)
            for key in ('CFBundleSupportedPlatforms', 'DTPlatformName'):
                if key in info:
                    platform.setdefault(key, info[key])
    if not points:
        return
    # 裁剪固件保留了系统扩展，却可能没有框架的扩展点声明；lsd 注册扩展需要这些声明。
    directory = staging / framework
    directory.mkdir(parents=True, exist_ok=True)
    directory.chmod(0o755)
    target = directory / 'Info.plist'
    content = plistlib.dumps({
        'CFBundleIdentifier': 'com.apple.BrowserEngineKit',
        'CFBundleExecutable': 'BrowserEngineKit',
        'CFBundleName': 'BrowserEngineKit',
        'CFBundlePackageType': 'FMWK',
        **platform,
        'NSExtensionSDK': {point: {
            'EXExtensionPointIsPublic': True,
            'NSExtension': {
                'NSExtensionPointIdentifier': point,
                'NSExtensionAttributes': {
                    'NSExtensionPointName': point,
                    'NSExtensionPointVersion': '1.0',
                },
            },
        } for point in sorted(points)},
    }, fmt=plistlib.FMT_BINARY)
    if not target.exists() or target.read_bytes() != content:
        target.write_bytes(content)
    sources.setdefault(framework, directory)
    sources[metadata] = target


def add_tree(sources, root, prefix='', exclude=()):
    for base, directories, files in os.walk(root):
        relative = Path(base).relative_to(root)
        def included(name):
            candidate = (relative / name).as_posix()
            return not any(candidate == path or candidate.startswith(path + '/') for path in exclude)
        directories[:] = [name for name in directories if included(name)]
        for name in directories + files:
            if not included(name): continue
            path = Path(base) / name
            sources[(Path(prefix) / path.relative_to(root)).as_posix()] = path


def add_project_sources(sources, repo, services):
    sources['usr/local/share/runtime/providers.plist'] = repo / 'guest/runtime-manager/providers.plist'
    render = repo / 'guest/runtime-render'
    sources['System/Library/BackBoard/EventProcessorConfiguration.plist'] = render / 'EventProcessorConfiguration.plist'
    sources['private/var/Managed Preferences/mobile/com.apple.springboard.plist'] = render / 'com.apple.springboard.plist'
    for name in ('com.apple.purplebuddy.plist', 'com.apple.assistant.support.plist', 'com.apple.assistant.backedup.plist'):
        sources['private/var/mobile/Library/Preferences/' + name] = render / name
    sources['usr/local/libexec/runtime-ea-consumer.app/Info.plist'] = repo / 'guest/runtime-ea-consumer/Info.plist'
    for source, destination in {
        'runtime-installer': 'usr/local/bin/runtime-installer',
        'runtime-ea-consumer': 'usr/local/libexec/runtime-ea-consumer.app/runtime-ea-consumer',
        'H264H7.videoencoder': 'System/Library/VideoEncoders/H264H7.videoencoder',
        'RuntimeManager': 'usr/local/bin/runtime-manager',
        'RuntimeServices': 'usr/local/bin/runtime-services',
        'runtime-scene-host': 'usr/local/bin/runtime-scene-host',
        'libRuntimeTouch.dylib': 'usr/local/lib/libRuntimeTouch.dylib',
        'libRuntimeCarPlayPairing.dylib': 'usr/local/lib/libRuntimeCarPlayPairing.dylib',
        'libRuntimeCarPlaySession.dylib': 'usr/local/lib/libRuntimeCarPlaySession.dylib',
        'libRuntimeCarPlayService.dylib': 'usr/local/lib/libRuntimeCarPlayService.dylib',
        'libRuntimeCarPlayApp.dylib': 'usr/local/lib/libRuntimeCarPlayApp.dylib',
    }.items(): sources[destination] = services / source
    driver = 'System/Library/Audio/Plug-Ins/HAL/RuntimeAudio.driver'
    sources[driver] = services / 'RuntimeAudio.driver'
    add_tree(sources, sources[driver], driver)
    add_tree(sources, services / 'reims-graphics.bundle', 'System/Library/Extensions/reims-graphics.bundle')


def main():
    repo = Path(__file__).resolve().parents[1]
    arguments = sys.argv[1:]
    include_apple = True
    if arguments and arguments[0] == '--no-apple-resources':
        include_apple = False
        arguments = arguments[1:]
    if len(arguments) != 4:
        raise SystemExit('Usage: package-runtime-assets.py [--no-apple-resources] FIRMWARE SERVICES OUTPUT STAGING')
    firmware, services, output, staging = map(Path, arguments)
    if include_apple:
        package_full(repo, firmware, services, output, staging)
    else:
        sources = {}
        add_project_sources(sources, repo, services)
        output.mkdir(parents=True, exist_ok=True)
        package_files(sources, output)


def package_full(repo, firmware, services, output, staging):
    staging = staging / 'system'
    state = {'tools': {
        name: (repo / name).stat().st_mtime_ns for name in (
            'scripts/package-runtime-assets.py', 'guest/runtime-webkit/prepare-data.sh')}}
    state_file = staging / 'package-input.json'
    if staging.exists() and (not state_file.exists() or json.loads(state_file.read_text()) != state):
        shutil.rmtree(staging)
    output.mkdir(parents=True, exist_ok=True)
    staging.mkdir(parents=True, exist_ok=True)
    subprocess.run(['sh', str(repo / 'guest/runtime-webkit/prepare-data.sh'), str(staging), '0'], check=True)
    for name, target in {'etc': 'private/etc', 'var': 'private/var', 'tmp': 'private/var/tmp'}.items():
        link = staging / name
        if not link.is_symlink(): link.symlink_to(target)
    (staging / 'private/preboot').mkdir(parents=True, exist_ok=True)
    state_file.write_text(json.dumps(state))
    desktop = repo / 'local/carplay'
    # CoreAnimation's HDRProcessor looks for this framework directory during GPU
    # startup; the firmware omits it, so backboardd aborts without it.
    hdr = staging / 'System/Library/PrivateFrameworks/HDRProcessing.framework'
    hdr.mkdir(parents=True, exist_ok=True)
    # WebCore localizes editing commands through its framework bundle.
    webcore = staging / 'System/Library/PrivateFrameworks/WebCore.framework'
    webcore.mkdir(parents=True, exist_ok=True)
    (webcore / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.apple.WebCore', 'CFBundleName': 'WebCore',
        'CFBundlePackageType': 'FMWK', 'CFBundleDevelopmentRegion': 'en'}))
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
    # Project-owned components come only from the declared build outputs.
    # Android routes Bluetooth output. The iOS HAL plug-in retries bluetoothd continuously.
    add_tree(sources, firmware, exclude=('usr/local', 'usr/libexec/MobileGestaltHelper',
                                'System/Library/Audio/Plug-Ins/HAL/BTAudioHALPlugin.driver'))
    expand_system_extensions(sources, firmware)
    add_tree(sources, desktop / 'resources')
    normalize_cryptex_layout(sources, staging)
    add_browser_engine_metadata(sources, staging)
    # The trimmed firmware has no contact autofill database. AutoFillUI requires
    # the mapping table even for ordinary text fields.
    autofill = 'System/Library/PrivateFrameworks/AutoFillUI.framework'
    if autofill not in sources:
        directory = staging / autofill
        directory.mkdir(parents=True, exist_ok=True)
        directory.chmod(0o755)
        sources[autofill] = directory
    for name, content in (
            ('Info.plist', {'CFBundleIdentifier': 'com.apple.AutoFillUI',
                            'CFBundleExecutable': 'AutoFillUI', 'CFBundlePackageType': 'FMWK'}),
            ('ABAutoCompleteMappings.plist', {'Mappings': []})):
        path = autofill + '/' + name
        if path not in sources:
            resource = staging / path
            resource.parent.mkdir(parents=True, exist_ok=True)
            resource.write_bytes(plistlib.dumps(content, fmt=plistlib.FMT_BINARY))
            sources[path] = resource
    # Third-party icons belong to the installed application bundle.
    icons = 'System/Library/PrivateFrameworks/CarPlayUIServices.framework/Icons/'
    for path in list(sources):
        if path.startswith(icons) and not path.startswith(icons + 'com.apple.'):
            del sources[path]
    sources['Applications/CarPlay.app'] = desktop / 'CarPlay.app'
    add_tree(sources, desktop / 'CarPlay.app', 'Applications/CarPlay.app')
    add_tree(sources, desktop / 'SystemConfiguration', 'System/Library/SystemConfiguration')
    add_tree(sources, desktop / 'powerd.bundle', 'System/Library/CoreServices/powerd.bundle')
    sources['usr/libexec/configd'] = desktop / 'configd'
    sources['Library/Preferences/SystemConfiguration'] = sc
    # An empty inventory lets AssistantServices cache the absence of offline dictation models.
    dictation = staging / 'private/var/Managed Preferences/mobile/com.apple.assistant.support.plist'
    dictation.write_bytes(plistlib.dumps({'Offline Dictation Status': {}}))
    sources['System/Library/PrivateFrameworks/HDRProcessing.framework'] = hdr
    sources['System/Library/PrivateFrameworks/WebCore.framework'] = webcore
    sources['System/Library/PrivateFrameworks/WebCore.framework/Info.plist'] = webcore / 'Info.plist'
    for name in ('etc', 'var', 'tmp'): sources[name] = staging / name
    for directory in ('private', 'usr'):
        if (staging / directory).exists(): add_tree(sources, staging / directory, directory)
    add_project_sources(sources, repo, services)
    for relative in tuple(sources):
        if not relative.startswith(('usr/local/', 'System/Library/VideoEncoders/')): continue
        for parent in Path(relative).parents:
            directory = parent.as_posix()
            if directory == '.': break
            if directory in sources: continue
            prepared = staging / parent
            prepared.mkdir(parents=True, exist_ok=True)
            prepared.chmod(0o755)
            sources[directory] = prepared
    for folder in ('mobile/Library/Preferences', 'preferences'):
        sources[f'private/var/{folder}/com.apple.audiomxd.plist'] = audio
    for name in ('System/Library/xpc/launchd.plist', 'Applications/CarPlay.app/CarPlay',
                 'System/Library/Extensions/IOHIDFamily.kext/PlugIns/IOHIDLib.plugin/Info.plist',
                 'Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/Info.plist',
                 'Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio',
                 'Library/Audio/Tunings/AID8008/VAD/graph_configurations.plist',
                 'usr/libexec/audiomxd', 'usr/libexec/airplayd', 'usr/sbin/wifid', 'usr/libexec/carkitd'):
        if name not in sources:
            raise FileNotFoundError(f'Missing runtime firmware component: {name}')
    package_files(sources, output)


if __name__ == "__main__":
    main()
