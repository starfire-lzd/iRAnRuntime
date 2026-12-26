# SPDX-License-Identifier: GPL-3.0-or-later
import gzip
import importlib.util
import json
import os
import plistlib
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('runtime_packager', Path(__file__).resolve().parents[2] / 'scripts/package-runtime-assets.py')
packager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packager)


class RuntimeAssetPackaging(unittest.TestCase):
    def test_project_only_mode_does_not_read_apple_resources(self):
        import sys
        from unittest import mock

        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            services, output, staging = [repo / name for name in ('services', 'output', 'staging')]
            # Build the fixture from the common mapping, using no firmware or desktop tree.
            sources = {}
            packager.add_project_sources(sources, repo, services)
            for relative, source in sources.items():
                if relative.endswith('RuntimeAudio.driver'):
                    source.mkdir(parents=True)
                    (source / 'RuntimeAudio').write_bytes(b'project audio')
                else:
                    source.parent.mkdir(parents=True, exist_ok=True)
                    source.write_bytes(relative.encode())
            graphics = services / 'reims-graphics.bundle/Contents/Info.plist'
            graphics.parent.mkdir(parents=True)
            graphics.write_bytes(b'project graphics')
            # Stale full-mode staging and assets must not enter the reduced APK.
            stale = staging / 'system/usr/lib/apple.dylib'
            stale.parent.mkdir(parents=True)
            stale.write_bytes(b'apple library')
            output.mkdir()
            retired = 'usr/lib/apple.dylib'
            packager.package_files({retired: stale}, output)
            original_walk = os.walk
            def walk(root, *args, **kwargs):
                self.assertTrue(Path(root).is_relative_to(services), root)
                return original_walk(root, *args, **kwargs)
            with mock.patch.object(packager, '__file__', str(repo / 'scripts/package-runtime-assets.py')), \
                    mock.patch.object(sys, 'argv', ['package-runtime-assets.py', '--no-apple-resources',
                        str(repo / 'local/firmware/root'), str(services), str(output), str(staging)]), \
                    mock.patch.object(packager.os, 'walk', side_effect=walk), \
                    mock.patch.object(packager.subprocess, 'run', side_effect=AssertionError('unexpected tool')):
                packager.main()
            entries = json.loads((output / 'runtime-manifest.json').read_text())
            self.assertIn('usr/local/bin/runtime-manager', entries)
            self.assertIn('usr/local/share/runtime/providers.plist', entries)
            self.assertIn('System/Library/Extensions/reims-graphics.bundle/Contents/Info.plist', entries)
            self.assertIn('System/Library/Audio/Plug-Ins/HAL/RuntimeAudio.driver/RuntimeAudio', entries)
            self.assertNotIn(retired, entries)
            self.assertFalse((output / 'runtime-files' / packager.asset_path(retired)).exists())
            self.assertFalse(any(path.startswith(('Applications/', 'System/Cryptexes/')) for path in entries))
            self.assertFalse((repo / 'local').exists())
            self.assertFalse((repo / 'build/host/fwprep').exists())
            self.assertFalse((staging / 'system/package-input.json').exists())

    def test_old_cryptex_tree_is_packaged_on_preboot_without_changing_firmware(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            original = 'System/Cryptexes/OS'
            destination = 'private/preboot/Cryptexes/OS'
            firmware = root / 'firmware'
            content = firmware / original
            content.mkdir(parents=True)
            executable = content / 'System/Library/Example'
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b'cryptex executable')
            executable.chmod(0o755)
            sources = {original: content}
            sources.update({path.relative_to(firmware).as_posix(): path for path in content.rglob('*')})
            packager.normalize_cryptex_layout(sources, root / 'staging')
            output = root / 'assets'
            output.mkdir()
            packager.package_files(sources, output)
            entries = json.loads((output / 'runtime-manifest.json').read_text())
            self.assertEqual(entries[original]['kind'], 'link')
            self.assertEqual(entries[original]['target'], '../../private/preboot/Cryptexes/OS')
            self.assertEqual(entries[destination]['kind'], 'directory')
            relative = destination + '/System/Library/Example'
            self.assertEqual(entries[relative]['mode'], 0o755)
            self.assertEqual(gzip.decompress((output / 'runtime-files' / packager.asset_path(relative)).read_bytes()),
                             b'cryptex executable')
            self.assertFalse(any(path.startswith(original + '/') for path in entries))
            self.assertEqual(sources[relative], executable)
            self.assertTrue(content.is_dir() and not content.is_symlink())
            self.assertEqual(executable.read_bytes(), b'cryptex executable')
            self.assertFalse((firmware / destination).exists())

    def test_preboot_cryptex_layout_is_preserved(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            firmware = root / 'firmware'
            original = 'System/Cryptexes/OS'
            destination = 'private/preboot/Cryptexes/OS'
            content = firmware / destination
            content.mkdir(parents=True)
            (content / 'payload').write_bytes(b'native layout')
            link = firmware / original
            link.parent.mkdir(parents=True)
            link.symlink_to('../../private/preboot/Cryptexes/OS')
            sources = {original: link, destination: content, destination + '/payload': content / 'payload'}
            before = sources.copy()
            packager.normalize_cryptex_layout(sources, root / 'staging')
            self.assertEqual(sources, before)
            self.assertFalse((root / 'staging').exists())
            output = root / 'assets'
            output.mkdir()
            packager.package_files(sources, output)
            entries = json.loads((output / 'runtime-manifest.json').read_text())
            self.assertEqual(entries[original]['target'], os.readlink(link))
            self.assertEqual(gzip.decompress((output / 'runtime-files' /
                packager.asset_path(destination + '/payload')).read_bytes()), b'native layout')

    def test_browser_engine_extension_points_are_packaged_without_framework_metadata(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            sources = {}
            for name, point in (
                    ('WebContent', 'webcontent'), ('EnhancedWebContent', 'webcontent'),
                    ('GPU', 'rendering'), ('Networking', 'networking'), ('Other', 'unrelated')):
                relative = f'System/Library/ExtensionKit/Extensions/{name}.appex/Info.plist'
                path = root / 'firmware' / relative
                path.parent.mkdir(parents=True)
                identifier = ('com.example.other' if point == 'unrelated' else
                              'com.apple.web-browser-engine.' + point)
                path.write_bytes(plistlib.dumps({'CFBundleSupportedPlatforms': ['iPhoneOS'],
                    'DTPlatformName': 'iphoneos', 'CFBundleVersion': 'extension-version',
                    'EXAppExtensionAttributes': {'EXExtensionPointIdentifier': identifier}}))
                sources[relative] = path
            packager.add_browser_engine_metadata(sources, root / 'staging')
            output = root / 'assets'
            output.mkdir()
            packager.package_files(sources, output)
            relative = 'System/Library/Frameworks/BrowserEngineKit.framework/Info.plist'
            payload = output / 'runtime-files' / packager.asset_path(relative)
            info = plistlib.loads(gzip.decompress(payload.read_bytes()))
            self.assertEqual(info['CFBundleIdentifier'], 'com.apple.BrowserEngineKit')
            self.assertEqual(info['CFBundleExecutable'], 'BrowserEngineKit')
            self.assertEqual(info['CFBundlePackageType'], 'FMWK')
            self.assertEqual(info['CFBundleSupportedPlatforms'], ['iPhoneOS'])
            self.assertEqual(info['DTPlatformName'], 'iphoneos')
            self.assertNotIn('CFBundleVersion', info)
            points = {'com.apple.web-browser-engine.' + suffix for suffix in ('webcontent', 'rendering', 'networking')}
            self.assertEqual(info['NSExtensionSDK'], {
                point: {'EXExtensionPointIsPublic': True, 'NSExtension': {
                    'NSExtensionPointIdentifier': point, 'NSExtensionAttributes': {
                        'NSExtensionPointName': point, 'NSExtensionPointVersion': '1.0'}}} for point in points})
            self.assertEqual(sources[relative], root / 'staging' / relative)
            before = sources[relative].stat().st_mtime_ns
            packager.add_browser_engine_metadata(sources, root / 'staging')
            self.assertEqual(sources[relative].stat().st_mtime_ns, before)

    def test_existing_browser_engine_framework_metadata_is_preserved(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            relative = 'System/Library/Frameworks/BrowserEngineKit.framework/Info.plist'
            original = root / 'original.plist'
            content = plistlib.dumps({'CFBundleIdentifier': 'com.apple.BrowserEngineKit',
                                     'NSExtensionSDK': {'original': {'Custom': True}}})
            original.write_bytes(content)
            sources = {relative: original}
            packager.add_browser_engine_metadata(sources, root / 'staging')
            self.assertEqual(sources, {relative: original})
            self.assertEqual(original.read_bytes(), content)
            self.assertFalse((root / 'staging').exists())

    def test_system_extension_links_are_packaged_as_directories(self):
        with tempfile.TemporaryDirectory() as folder:
            firmware = Path(folder) / 'firmware'
            output = Path(folder) / 'assets'
            output.mkdir()
            relative = 'System/Library/ExtensionKit/Extensions/WebContentExtension.appex'
            content = firmware / 'System/Cryptexes/OS' / relative
            content.mkdir(parents=True)
            (content / 'Info.plist').write_bytes(b'extension metadata')
            (content / 'WebContent').write_bytes(b'extension executable')
            (content / 'WebContent').chmod(0o755)
            link = firmware / relative
            link.parent.mkdir(parents=True)
            for target in (os.path.relpath(content, link.parent), '/' + content.relative_to(firmware).as_posix()):
                if link.is_symlink(): link.unlink()
                link.symlink_to(target)
                sources = {relative: link}
                packager.expand_system_extensions(sources, firmware)
                packager.package_files(sources, output)
                entries = json.loads((output / 'runtime-manifest.json').read_text())
                self.assertEqual(entries[relative]['kind'], 'directory')
                self.assertEqual(entries[relative + '/Info.plist']['kind'], 'file')
                self.assertEqual(entries[relative + '/WebContent']['mode'], 0o755)
                self.assertTrue(link.is_symlink())
                self.assertEqual((content / 'Info.plist').read_bytes(), b'extension metadata')

    def test_unchanged_files_are_not_recompressed_and_updates_replace_payload(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            source = base / 'library'
            source.write_bytes(b'old library')
            output = base / 'assets'
            output.mkdir()
            sources = {'usr/lib/library': source}
            packager.package_files(sources, output)
            payload = output / 'runtime-files/f-usr/f-lib/f-library.rtd'
            before = payload.stat().st_mtime_ns
            packager.package_files(sources, output)
            self.assertEqual(payload.stat().st_mtime_ns, before)
            self.assertEqual(gzip.decompress(payload.read_bytes()), b'old library')
            info = source.stat()
            source.write_bytes(b'new library')
            os.utime(source, ns=(info.st_atime_ns, info.st_mtime_ns + 1000000))
            packager.package_files(sources, output)
            self.assertEqual(gzip.decompress(payload.read_bytes()), b'new library')
            packager.package_files({}, output)
            self.assertFalse(payload.exists())
            self.assertEqual(json.loads((output / 'runtime-manifest.json').read_text()), {})

    def test_upgrade_replaces_system_identities_without_resetting_user_preferences(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sample = root / 'fixture'
            sample.write_bytes(b'value')
            managed = ['private/etc/passwd', 'private/etc/master.passwd', 'private/etc/group']
            preference = 'private/var/mobile/Library/Preferences/example.plist'
            catalog = 'private/var/tmp/runtime-applications.plist'
            packager.package_files(dict.fromkeys(managed + [preference, catalog], sample), root)
            entries = json.loads((root / 'runtime-manifest.json').read_text())
            for name in managed:
                self.assertNotIn('seed', entries[name])
            self.assertTrue(entries[preference]['seed'])
            self.assertTrue(entries[catalog]['seed'])

    def test_symlink_is_recorded_without_copying_its_target(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            source = base / 'link'
            source.symlink_to('../../System/library')
            output = base / 'assets'
            output.mkdir()
            packager.package_files({'usr/lib/link': source}, output)
            entry = json.loads((output / 'runtime-manifest.json').read_text())['usr/lib/link']
            self.assertEqual(entry['kind'], 'link')
            self.assertEqual(entry['target'], '../../System/library')
            self.assertFalse((output / 'runtime-files').exists())

    def test_raw_system_services_and_applications_need_no_launcher_or_user_ipa(self):
        import plistlib
        import shutil
        import subprocess
        import sys
        from unittest import mock

        actual_repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            for relative in ('scripts/package-runtime-assets.py', 'guest/runtime-webkit/prepare-data.sh',
                             'guest/runtime-render/EventProcessorConfiguration.plist',
                             'guest/runtime-render/com.apple.springboard.plist',
                             'guest/runtime-render/com.apple.purplebuddy.plist',
                             'guest/runtime-render/com.apple.assistant.support.plist',
                             'guest/runtime-render/com.apple.assistant.backedup.plist',
                             'guest/runtime-ea-consumer/Info.plist'):
                target = repo / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(actual_repo / relative, target)
            firmware, services, output, staging = [repo / name for name in ('firmware', 'services', 'output', 'staging')]
            for root in (firmware, services, output, staging):
                root.mkdir()
            extension_info = firmware / 'System/Library/ExtensionKit/Extensions/WebContent.appex/Info.plist'
            extension_info.parent.mkdir(parents=True)
            extension_info.write_bytes(plistlib.dumps({'EXAppExtensionAttributes': {
                'EXExtensionPointIdentifier': 'com.apple.web-browser-engine.webcontent'}}))
            declarations = {'LaunchDaemons': [{'Label': 'system.example', 'ProgramArguments': ['/usr/libexec/example', '-d'],
                'UserName': 'mobile', 'EnvironmentVariables': {'Example': 'value'},
                'MachServices': {'system.example': {'ResetAtClose': True}}}]}
            raw_launchd = plistlib.dumps(declarations, fmt=plistlib.FMT_BINARY)
            launchd = firmware / 'System/Library/xpc/launchd.plist'
            launchd.parent.mkdir(parents=True)
            launchd.write_bytes(raw_launchd)
            provider = repo / 'guest/runtime-manager/providers.plist'
            provider.parent.mkdir(parents=True)
            raw_provider = plistlib.dumps({'Providers': [{'Label': 'runtime.example', 'Program': '/usr/local/bin/runtime-manager'}]})
            provider.write_bytes(raw_provider)
            for relative in ('usr/libexec/installd', 'System/Library/CoreServices/iconservicesagent',
                             'System/Library/Extensions/IOHIDFamily.kext/PlugIns/IOHIDLib.plugin/Info.plist',
                             'Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/Info.plist',
                             'Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio',
                             'Library/Audio/Tunings/AID8008/VAD/graph_configurations.plist',
                             'usr/libexec/audiomxd', 'usr/libexec/airplayd', 'usr/sbin/wifid', 'usr/libexec/carkitd'):
                target = firmware / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(b'system')
            dirty = ('usr/local/bin/launch-backboard', 'usr/local/bin/launch-wireless',
                     'usr/local/bin/launch-diagnostic', 'usr/local/bin/launch-display',
                     'usr/local/bin/launch-input', 'usr/local/bin/idroid-dns',
                     'usr/local/bin/runtime-trustd', 'usr/local/bin/unknown-probe',
                     'usr/local/bin/runtime-board-xpc', 'usr/libexec/MobileGestaltHelper',
                     'usr/local/bin/runtime-carplay-prompt', 'usr/local/bin/runtime-acc-transport',
                     'usr/local/bin/runtime-manager', 'usr/local/bin/runtime-services',
                     'usr/local/lib/libInputDiagnostic.dylib', 'usr/local/lib/libRuntimeApplication.dylib',
                     'usr/local/share/trust-tests/root.der',
                     'usr/local/libexec/runtime-ea-consumer.app/Diagnostic.dat')
            for relative in dirty:
                target = firmware / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(b'stale project component')
            native = firmware / 'usr/lib/system/libsystem_kernel.dylib'
            native.parent.mkdir(parents=True)
            native.write_bytes(b'native system library')
            cache = firmware / 'System/Cryptexes/OS/System/Library/Caches/com.apple.dyld/idroid-cpu'
            cache.parent.mkdir(parents=True)
            cache.write_bytes(b'prepared cpu cache')
            for name in ('RuntimeManager', 'RuntimeServices', 'RuntimeTrust', 'runtime-installer', 'runtime-scene-host',
                         'runtime-board-xpc', 'MobileGestaltHelper', 'idroid-dns', 'runtime-acc-transport',
                         'runtime-ea-consumer', 'H264H7.videoencoder',
                         'libRuntimeTouch.dylib', 'libRuntimeCarPlayPairing.dylib',
                         'libRuntimeCarPlaySession.dylib', 'libRuntimeCarPlayService.dylib',
                         'libRuntimeCarPlayApp.dylib', 'runtime-carplay-prompt',
                         'RuntimeDisplay', 'RuntimeRender', 'runtime-carplay'):
                (services / name).write_bytes(name.encode())
            (services / 'libRuntimeApplication.dylib').write_bytes(b'stale project component')
            bluetooth = 'System/Library/Audio/Plug-Ins/HAL/BTAudioHALPlugin.driver'
            (firmware / bluetooth).mkdir(parents=True)
            (firmware / bluetooth / 'Info.plist').write_bytes(b'bluetooth')
            driver = services / 'RuntimeAudio.driver'
            driver.mkdir()
            (driver / 'Info.plist').write_bytes(b'audio factory')
            (driver / 'RuntimeAudio').write_bytes(b'audio driver')
            desktop = repo / 'local/carplay'
            bundle = desktop / 'CarPlay.app'
            bundle.mkdir(parents=True)
            raw_info = plistlib.dumps({'CFBundleIdentifier': 'com.apple.CarPlayApp', 'CFBundleExecutable': 'CarPlay'})
            (bundle / 'Info.plist').write_bytes(raw_info)
            (bundle / 'CarPlay').write_bytes(b'system-application')
            (bundle / 'CarPlay').chmod(0o755)
            (desktop / 'configd').write_bytes(b'configd')
            real_run = subprocess.run
            calls = []

            def run(command, **kwargs):
                calls.append(command)
                name = Path(command[0]).name
                if name == 'fwprep':
                    root = Path(command[command.index('-root') + 1])
                    preference = root / 'private/var/mobile/Library/Preferences/.GlobalPreferences.plist'
                    preference.parent.mkdir(parents=True, exist_ok=True)
                    preference.write_bytes(plistlib.dumps({'AppleLocale': 'zh_CN'}))
                    return subprocess.CompletedProcess(command, 0)
                self.assertEqual(name, 'sh', 'Packaging must not compile or generate a launcher')
                return real_run(command, **kwargs)

            def read_asset(relative):
                return gzip.decompress((output / 'runtime-files' / packager.asset_path(relative)).read_bytes())

            retired = ('usr/local/bin/runtime-board-xpc', 'usr/libexec/MobileGestaltHelper',
                       'usr/local/bin/runtime-carplay-prompt', 'usr/local/bin/runtime-acc-transport',
                       'usr/local/lib/libRuntimeApplication.dylib')
            packager.package_files({path: firmware / path for path in retired}, output)
            with mock.patch.object(packager, '__file__', str(repo / 'scripts/package-runtime-assets.py')), \
                    mock.patch.object(sys, 'argv', ['package-runtime-assets.py', *map(str, (firmware, services, output, staging))]), \
                    mock.patch.object(packager.subprocess, 'run', side_effect=run):
                packager.main()
                packager.main()
            autofill = 'System/Library/PrivateFrameworks/AutoFillUI.framework/'
            self.assertEqual(plistlib.loads(read_asset(autofill + 'ABAutoCompleteMappings.plist')), {'Mappings': []})
            browser = plistlib.loads(read_asset('System/Library/Frameworks/BrowserEngineKit.framework/Info.plist'))
            self.assertEqual(browser['NSExtensionSDK'], {'com.apple.web-browser-engine.webcontent': {
                'EXExtensionPointIsPublic': True, 'NSExtension': {
                    'NSExtensionPointIdentifier': 'com.apple.web-browser-engine.webcontent',
                    'NSExtensionAttributes': {'NSExtensionPointName': 'com.apple.web-browser-engine.webcontent',
                                            'NSExtensionPointVersion': '1.0'}}}})
            self.assertNotIn('CFBundleSupportedPlatforms', browser)
            self.assertNotIn('DTPlatformName', browser)
            preferences = 'private/var/mobile/Library/Preferences/'
            self.assertEqual(plistlib.loads(read_asset(preferences + 'com.apple.assistant.backedup.plist'))['Session Language'], 'zh-CN')
            entries = json.loads((output / 'runtime-manifest.json').read_text())
            self.assertIn('private/preboot', entries)
            self.assertEqual(read_asset('System/Library/xpc/launchd.plist'), raw_launchd)
            self.assertEqual(read_asset('usr/local/share/runtime/providers.plist'), raw_provider)
            self.assertEqual(read_asset('Applications/CarPlay.app/Info.plist'), raw_info)
            self.assertEqual(read_asset('Applications/CarPlay.app/CarPlay'), b'system-application')
            self.assertEqual(entries['Applications/CarPlay.app/CarPlay']['mode'] & 0o111, 0o111)
            plugin = 'System/Library/VideoEncoders/H264H7.videoencoder'
            self.assertIn('System/Library/VideoEncoders', entries)
            self.assertEqual(read_asset(plugin), b'H264H7.videoencoder')
            self.assertNotIn('usr/local/lib/libRuntimeVideo.dylib', entries)
            hal = 'System/Library/Audio/Plug-Ins/HAL/RuntimeAudio.driver'
            self.assertNotIn(bluetooth + '/Info.plist', entries)
            self.assertIn(hal, entries)
            self.assertEqual(read_asset(hal + '/Info.plist'), b'audio factory')
            self.assertEqual(read_asset(hal + '/RuntimeAudio'), b'audio driver')
            self.assertEqual(read_asset('usr/local/bin/runtime-manager'), b'RuntimeManager')
            self.assertEqual(read_asset('usr/local/bin/runtime-services'), b'RuntimeServices')
            self.assertEqual(read_asset('usr/local/libexec/runtime-ea-consumer.app/runtime-ea-consumer'), b'runtime-ea-consumer')
            self.assertIn('usr/local/libexec/runtime-ea-consumer.app/Info.plist', entries)
            for relative in retired:
                self.assertNotIn(relative, entries)
                self.assertFalse((output / 'runtime-files' / packager.asset_path(relative)).exists())
            self.assertEqual(read_asset('usr/lib/system/libsystem_kernel.dylib'), b'native system library')
            self.assertEqual(read_asset('private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/idroid-cpu'), b'prepared cpu cache')
            self.assertEqual(entries['System/Cryptexes/OS']['kind'], 'link')
            self.assertEqual(entries['System/Cryptexes/OS']['target'], '../../private/preboot/Cryptexes/OS')
            managed = 'private/var/Managed Preferences/mobile/com.apple.assistant.support.plist'
            self.assertNotIn('seed', entries[managed])
            self.assertEqual(plistlib.loads(read_asset(managed)), {
                'Offline Dictation Status': {}})
            self.assertEqual(entries[autofill.rstrip('/')]['mode'], 0o755)
            self.assertEqual(entries['usr/local/bin']['mode'], 0o755)
            for relative in dirty:
                if relative in ('usr/local/bin/runtime-manager', 'usr/local/bin/runtime-services'): continue
                self.assertNotIn(relative, entries)
            self.assertNotIn('usr/local/bin/runtime-trustd', entries)
            self.assertNotIn('usr/local/bin/idroid-dns', entries)
            for path in ('usr/local/bin/launch-backboard', 'usr/local/bin/launch-wireless',
                         'usr/local/bin/runtime-carplay', 'private/var/tmp/runtime-applications.plist'):
                self.assertNotIn(path, entries)
            self.assertFalse(any(path.endswith(('launch.c', 'RuntimeDisplay', 'RuntimeRender')) for path in entries))
            self.assertFalse(any(path.startswith('private/var/containers/Bundle/Application/') for path in entries))
            self.assertFalse((output / 'runtime-preinstalled.json').exists())
            self.assertFalse((repo / 'local/apps').exists())
            self.assertFalse((staging / 'system/wireless').exists())
            self.assertFalse((staging / 'system/launch.json').exists())
            self.assertEqual([Path(call[0]).name for call in calls], ['sh', 'fwprep', 'fwprep'] * 2)


# The installer uses Android's org.json API; use its JVM implementation here.
_JSON_JARS = sorted((Path.home() / '.gradle/caches/modules-2/files-2.1/org.json/json').glob('*/*/json-*.jar'))
_JSON_JARS = [path for path in _JSON_JARS if not path.name.endswith(('-sources.jar', '-javadoc.jar'))]


class RuntimeAssetInstallation(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import shutil
        import subprocess
        if not shutil.which('javac') or not shutil.which('java') or not _JSON_JARS:
            raise unittest.SkipTest('需要 JDK 和 org.json JVM 库')
        cls.compiled = tempfile.TemporaryDirectory()
        root = Path(cls.compiled.name)
        cls.classpath = os.pathsep.join((str(root), str(_JSON_JARS[-1])))
        sources = {
            'android/content/Context.java': '''package android.content;
import android.content.pm.*;
import android.content.res.AssetManager;
public class Context {
    private final AssetManager assets;
    private final PackageManager manager;
    public Context(String path,long stamp,long version,String fail) {
        assets = new AssetManager(path, fail); manager = new PackageManager(stamp, version);
    }
    public AssetManager getAssets() { return assets; }
    public PackageManager getPackageManager() { return manager; }
    public String getPackageName() { return "dev.iosruntime.fixture"; }
}''',
            'android/content/pm/PackageInfo.java': '''package android.content.pm;
public class PackageInfo {
    public long lastUpdateTime;
    public long version;
    public long getLongVersionCode() { return version; }
}''',
            'android/content/pm/PackageManager.java': '''package android.content.pm;
public class PackageManager {
    public static class NameNotFoundException extends Exception {}
    private final PackageInfo info = new PackageInfo();
    public PackageManager(long stamp,long version) { info.lastUpdateTime=stamp; info.version=version; }
    public PackageInfo getPackageInfo(String name,int flags) throws NameNotFoundException { return info; }
}''',
            'android/content/res/AssetManager.java': '''package android.content.res;
import java.io.*;
import java.nio.file.*;
public class AssetManager {
    private final Path root;
    private final String fail;
    public int opens;
    public AssetManager(String root,String fail) { this.root=Paths.get(root); this.fail=fail; }
    public InputStream open(String path) throws IOException {
        opens++;
        if (path.equals(fail)) throw new IOException("fixture asset failure: " + path);
        return Files.newInputStream(root.resolve(path));
    }
}''',
            'android/system/ErrnoException.java': '''package android.system;
public class ErrnoException extends Exception {}''',
            'android/system/Os.java': '''package android.system;
import java.nio.file.*;
import java.nio.file.attribute.*;
import java.util.*;
public class Os {
    public static void symlink(String value,String target) throws java.io.IOException {
        Files.createSymbolicLink(Paths.get(target), Paths.get(value));
    }
    public static void chmod(String path,int mode) throws java.io.IOException {
        Set<PosixFilePermission> result = EnumSet.noneOf(PosixFilePermission.class);
        PosixFilePermission[] bits = {PosixFilePermission.OTHERS_EXECUTE,PosixFilePermission.OTHERS_WRITE,
            PosixFilePermission.OTHERS_READ,PosixFilePermission.GROUP_EXECUTE,PosixFilePermission.GROUP_WRITE,
            PosixFilePermission.GROUP_READ,PosixFilePermission.OWNER_EXECUTE,PosixFilePermission.OWNER_WRITE,
            PosixFilePermission.OWNER_READ};
        for (int i=0;i<bits.length;i++) if ((mode & (1<<i)) != 0) result.add(bits[i]);
        Files.setPosixFilePermissions(Paths.get(path), result);
    }
}''',
            'android/util/Log.java': '''package android.util;
public class Log { public static int i(String tag,String message) { return 0; } }''',
            'RuntimeFirmware.java': '''package dev.iosruntime.ikernel;
import java.io.File;
class RuntimeFirmware {
    static boolean complete(File root) {
        return new File(root, "System/Library/xpc/launchd.plist").isFile()
            && new File(root, "System/Library/Caches/idroid/registry.bin").length() > 0
            && new File(root, "private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e").length() > 0;
    }
}''',
            'Check.java': '''package dev.iosruntime.ikernel;
import android.content.Context;
import java.io.File;
public class Check {
    public static void main(String[] args) throws Exception {
        Context context = new Context(args[1], Long.parseLong(args[2]), Long.parseLong(args[3]), args[5]);
        int[] updates = {0};
        java.util.function.Consumer<String> progress = message -> updates[0]++;
        if (args[4].equals("repair")) RuntimeAssets.repair(context, new File(args[0]), progress);
        else RuntimeAssets.install(context, new File(args[0]), progress);
        System.out.println(context.getAssets().opens + ":" + updates[0]);
    }
}''',
        }
        paths = []
        for name, text in sources.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            paths.append(str(path))
        source = Path(__file__).resolve().parents[2] / 'app/src/main/java/dev/iosruntime/ikernel/RuntimeAssets.java'
        subprocess.run(['javac', '-encoding', 'UTF-8', '-cp', cls.classpath, '-d', str(root),
                        *paths, str(source)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.compiled.cleanup()

    def assets(self, directory, version=1):
        directory.mkdir(exist_ok=True)
        entries = {}
        for name in ['Library', 'usr', 'usr/lib', *['empty/' + str(i) for i in range(80)]]:
            entries[name] = {'kind': 'directory', 'mode': 0o755, 'mtime': 1700000000000000000}
        files = {'usr/lib/fixture': f'version{version}'.encode(), 'usr/lib/unchanged': b'unchanged',
                 'preferences': f'seed{version}'.encode()}
        if version == 1:
            files['usr/lib/retired'] = b'retired'
        for name, content in files.items():
            entries[name] = {'kind': 'file', 'mode': 0o644, 'mtime': 1700000000000000000 + version * 1000000,
                             'size': len(content)}
            if name == 'usr/lib/unchanged':
                entries[name]['mtime'] = 1700000000000000000
            if name == 'preferences':
                entries[name]['seed'] = True
            payload = directory / 'runtime-files' / packager.asset_path(name)
            payload.parent.mkdir(parents=True, exist_ok=True)
            payload.write_bytes(gzip.compress(content))
        (directory / 'runtime-manifest.json').write_text(json.dumps(entries))

    def install(self, base, assets, stamp=100, version=1, repair=False, fail='', success=True):
        import subprocess
        result = subprocess.run(['java', '-cp', self.classpath, 'dev.iosruntime.ikernel.Check',
                                 str(base), str(assets), str(stamp), str(version),
                                 'repair' if repair else 'install', fail], capture_output=True, text=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
            return tuple(map(int, result.stdout.strip().split(':')))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('fixture asset failure', result.stderr)

    def test_full_resource_upgrade_hands_firmware_to_device_management(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            assets, base = directory / 'assets', directory / 'runtime'
            self.assets(assets)
            manifest = assets / 'runtime-manifest.json'
            entries = json.loads(manifest.read_text())
            firmware = ('System/Library/xpc/launchd.plist',
                        'System/Library/Caches/idroid/registry.bin',
                        'private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e')
            for path in firmware:
                content = b'firmware'
                entries[path] = dict(kind='file', mode=0o644, mtime=1700000000000000000, size=len(content))
                payload = assets / 'runtime-files' / packager.asset_path(path)
                payload.parent.mkdir(parents=True, exist_ok=True)
                payload.write_bytes(gzip.compress(content))
            manifest.write_text(json.dumps(entries))
            self.install(base, assets)
            self.assets(assets, version=2)
            self.install(base, assets, stamp=101, version=2)
            for path in firmware:
                self.assertEqual((base / 'root' / path).read_bytes(), b'firmware')
            installed = json.loads((base / 'runtime-manifest.json').read_text())
            self.assertTrue(all(path not in installed for path in firmware))
            self.assertEqual((base / 'root/usr/lib/fixture').read_bytes(), b'version2')

    def test_upgrade_moves_cryptex_directory_to_link_without_deleting_new_target(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            assets, base = root / 'assets', root / 'runtime'
            self.assets(assets)
            manifest = assets / 'runtime-manifest.json'
            entries = json.loads(manifest.read_text())
            metadata = dict(mode=0o755, mtime=1700000000000000000)
            old_root = 'System/Cryptexes/OS'
            old_file = old_root + '/System/Library/fixture'
            seed = 'private/var/mobile/Library/Preferences/kept'

            def add_file(path, content, seeded=False):
                entries[path] = dict(metadata, kind='file', size=len(content))
                if seeded: entries[path]['seed'] = True
                payload = assets / 'runtime-files' / packager.asset_path(path)
                payload.parent.mkdir(parents=True, exist_ok=True)
                payload.write_bytes(gzip.compress(content))

            for path in ('System', 'System/Cryptexes', old_root,
                         old_root + '/System', old_root + '/System/Library', 'retired-user-directory'):
                entries[path] = dict(metadata, kind='directory')
            add_file(old_file, b'old cryptex')
            add_file(seed, b'seed', True)
            manifest.write_text(json.dumps(entries))
            self.install(base, assets)
            (base / 'root' / seed).write_bytes(b'user preference')
            unmanaged = base / 'root/retired-user-directory/user-file'
            unmanaged.write_bytes(b'user file')
            for path in tuple(entries):
                if path == old_root or path.startswith(old_root + '/') or path in (seed, 'retired-user-directory'):
                    del entries[path]
            new_root = 'private/preboot/Cryptexes/OS'
            for path in ('private', 'private/preboot', 'private/preboot/Cryptexes', new_root,
                         new_root + '/System', new_root + '/System/Library'):
                entries[path] = dict(metadata, kind='directory')
            add_file(new_root + '/System/Library/fixture', b'new cryptex')
            entries[old_root] = dict(metadata, kind='link', target='../../private/preboot/Cryptexes/OS')
            manifest.write_text(json.dumps(entries))
            self.install(base, assets, stamp=101)
            self.assertTrue((base / 'root' / old_root).is_symlink())
            self.assertEqual((base / 'root' / old_file).read_bytes(), b'new cryptex')
            self.assertEqual((base / 'root' / new_root / 'System/Library/fixture').read_bytes(), b'new cryptex')
            self.assertEqual((base / 'root' / seed).read_bytes(), b'user preference')
            self.assertEqual(unmanaged.read_bytes(), b'user file')

    def test_upgrade_replaces_extension_link_before_writing_children(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            assets, base = root / 'assets', root / 'runtime'
            self.assets(assets)
            self.install(base, assets)
            extension = 'System/Library/ExtensionKit/Extensions/WebContentExtension.appex'
            original = base / 'root/System/Cryptexes/OS/WebContentExtension.appex'
            original.mkdir(parents=True)
            (original / 'Info.plist').write_bytes(b'original cryptex')
            link = base / 'root' / extension
            link.parent.mkdir(parents=True)
            link.symlink_to(original)
            manifest = assets / 'runtime-manifest.json'
            entries = json.loads(manifest.read_text())
            metadata = dict(mode=0o755, mtime=1700000000000000000)
            entries[extension + '/Info.plist'] = dict(metadata, kind='file', size=8)
            entries[extension] = dict(metadata, kind='directory')
            payload = assets / 'runtime-files' / packager.asset_path(extension + '/Info.plist')
            payload.parent.mkdir(parents=True)
            payload.write_bytes(gzip.compress(b'expanded'))
            manifest.write_text(json.dumps(entries))
            previous = base / 'runtime-manifest.json'
            old = json.loads(previous.read_text())
            old[extension] = dict(metadata, kind='link', target=str(original))
            previous.write_text(json.dumps(old))
            self.install(base, assets, stamp=101)
            self.assertFalse(link.is_symlink())
            self.assertEqual((link / 'Info.plist').read_bytes(), b'expanded')
            self.assertEqual((original / 'Info.plist').read_bytes(), b'original cryptex')

    def test_successful_same_apk_skips_manifest_and_file_scan_and_repair_restores(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            assets, base = root / 'assets', root / 'runtime'
            self.assets(assets)
            opens, updates = self.install(base, assets)
            self.assertEqual(opens, 5)
            self.assertLess(updates, 15)
            fixture = base / 'root/usr/lib/fixture'
            fixture.unlink()
            self.assertEqual(self.install(base, assets, fail='runtime-manifest.json'), (0, 1))
            self.assertFalse(fixture.exists())
            opens, _ = self.install(base, assets, repair=True)
            self.assertEqual(opens, 2)
            self.assertEqual(fixture.read_bytes(), b'version1')
            self.assertEqual(self.install(base, assets), (0, 1))

    def test_upgrade_preserves_seeds_and_unchanged_files_and_removes_retired(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            assets, base = root / 'assets', root / 'runtime'
            self.assets(assets)
            self.install(base, assets)
            (base / 'root/preferences').write_bytes(b'user preference')
            self.assets(assets, version=2)
            unchanged = 'runtime-files/' + packager.asset_path('usr/lib/unchanged')
            opens, _ = self.install(base, assets, stamp=101, version=2, fail=unchanged)
            self.assertEqual(opens, 2)
            self.assertEqual((base / 'root/usr/lib/fixture').read_bytes(), b'version2')
            self.assertEqual((base / 'root/preferences').read_bytes(), b'user preference')
            self.assertFalse((base / 'root/usr/lib/retired').exists())
            self.assertEqual(self.install(base, assets, stamp=101, version=2), (0, 1))

    def test_failed_upgrade_invalidates_completion_and_retry_repairs(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            assets, base = root / 'assets', root / 'runtime'
            self.assets(assets)
            self.install(base, assets)
            self.assets(assets, version=2)
            fixture = 'runtime-files/' + packager.asset_path('usr/lib/fixture')
            self.install(base, assets, stamp=101, version=2, fail=fixture, success=False)
            self.assertFalse((base / 'runtime-assets-installed').exists())
            self.install(base, assets, stamp=101, version=2)
            self.assertEqual((base / 'root/usr/lib/fixture').read_bytes(), b'version2')
            self.assertEqual(self.install(base, assets, stamp=101, version=2), (0, 1))

    def test_missing_completion_uses_incremental_repair(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            assets, base = root / 'assets', root / 'runtime'
            self.assets(assets)
            self.install(base, assets)
            (base / 'runtime-assets-installed').unlink()
            fixture = 'runtime-files/' + packager.asset_path('usr/lib/fixture')
            opens, _ = self.install(base, assets, fail=fixture)
            self.assertEqual(opens, 1)
            self.assertEqual(self.install(base, assets), (0, 1))

    def test_apk_replacement_with_same_version_rechecks_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            assets, base = root / 'assets', root / 'runtime'
            self.assets(assets)
            self.install(base, assets)
            opens, _ = self.install(base, assets, stamp=101)
            self.assertEqual(opens, 1)
            self.assertEqual(self.install(base, assets, stamp=101), (0, 1))
