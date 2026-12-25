# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import gzip
import unittest
import json
import xml.etree.ElementTree as ET
import zipfile

APP = Path(__file__).resolve().parents[2] / 'app'
ANDROID = '{http://schemas.android.com/apk/res/android}'


class RuntimeApkTest(unittest.TestCase):
    def check_guest_products(self, apk, entries):
        assets = APP / 'build/generated/guest/assets'
        products = {
            'RuntimeManager': 'usr/local/bin/runtime-manager',
            'RuntimeServices': 'usr/local/bin/runtime-services',
            'runtime-installer': 'usr/local/bin/runtime-installer',
            'runtime-scene-host': 'usr/local/bin/runtime-scene-host',
            'runtime-ea-consumer': 'usr/local/libexec/runtime-ea-consumer.app/runtime-ea-consumer',
            'H264H7.videoencoder': 'System/Library/VideoEncoders/H264H7.videoencoder',
        }
        for component in ('Touch', 'CarPlayApp', 'CarPlayPairing', 'CarPlayService', 'CarPlaySession'):
            name = f'libRuntime{component}.dylib'
            products[name] = 'usr/local/lib/' + name
        for part in ('RuntimeAudio', 'Info.plist', '_CodeSignature/CodeResources'):
            name = 'RuntimeAudio.driver/' + part
            products[name] = 'System/Library/Audio/Plug-Ins/HAL/' + name
        for source, destination in products.items():
            with self.subTest(destination=destination):
                self.assertIn(destination, entries)
                key = '/'.join('f-' + part for part in destination.split('/'))
                payload = gzip.decompress(apk.read(f'assets/runtime-files/{key}.rtd'))
                self.assertTrue(payload == (assets / source).read_bytes(), destination)

    def test_workspace_entry(self):
        for variant in ('main', 'debug'):
            manifest = ET.parse(APP / 'src' / variant / 'AndroidManifest.xml')
            activities = manifest.findall('application/activity')
            launchers = [a.get(ANDROID + 'name') for a in activities
                         for f in a.findall('intent-filter')
                         if any(c.get(ANDROID + 'name') == 'android.intent.category.LAUNCHER'
                                for c in f.findall('category'))]
            self.assertEqual(launchers, ['.RuntimeHomeActivity'] if variant == 'main' else [])
            if variant == 'main':
                components = {a.get(ANDROID + 'name'): a for a in manifest.find('application')}
                for name in ('.RuntimeHomeActivity', '.IpaTaskActivity', '.NativePanelActivity', '.RuntimeService'):
                    self.assertEqual(components[name].get(ANDROID + 'process'), ':native_panel')
                self.assertEqual(components['.NativePanelActivity'].get(ANDROID + 'exported'), 'false')
                document = components['.IpaTaskActivity']
                self.assertEqual(document.get(ANDROID + 'documentLaunchMode'), 'intoExisting')
                self.assertEqual(document.get(ANDROID + 'exported'), 'true')
                self.assertNotIn('.HostActivity', components)
                self.assertNotIn('.LiveSurfaceActivity', components)

    def test_bundled_workspaces(self):
        outputs = APP / 'build/outputs/apk'
        if not (outputs / 'release').exists() or not (outputs / 'debug').exists():
            self.skipTest('Build Debug and Release APKs first')
        for variant in ('debug', 'release'):
            with self.subTest(variant=variant):
                packages = list((outputs / variant).glob('*.apk'))
                self.assertTrue(packages)
                for package in packages:
                    with zipfile.ZipFile(package) as apk:
                        for library in ('ikernel', 'runtimegpu', 'displayrelay', 'reims_vgpu'):
                            self.assertGreater(apk.getinfo(f'lib/arm64-v8a/lib{library}.so').file_size, 0)
                        self.assertFalse(any(Path(name).name == 'libruntime_ipa.so'
                                             for name in apk.namelist()))
                        for name in ('runtime-manifest.json',
                                     'runtime-files/f-usr/f-local/f-bin/f-runtime-manager.rtd',
                                     'runtime-files/f-usr/f-local/f-bin/f-runtime-services.rtd',
                                     'runtime-files/f-usr/f-local/f-bin/f-runtime-installer.rtd',
                                     'runtime-files/f-usr/f-local/f-bin/f-runtime-scene-host.rtd',
                                     'runtime-files/f-System/f-Library/f-xpc/f-launchd.plist.rtd',
                                     'runtime-files/f-usr/f-local/f-share/f-runtime/f-providers.plist.rtd',
                                     'runtime-files/f-Applications/f-CarPlay.app/f-CarPlay.rtd'):
                            self.assertGreater(apk.getinfo('assets/' + name).file_size, 0)
                        self.assertNotIn('assets/runtime-preinstalled.json', apk.namelist())
                        for name in apk.namelist():
                            self.assertNotIn('com.autonavi.amap', name.lower())
                            self.assertNotIn('AMapiPhone.app', name)
                            self.assertNotIn('AB095995-2A05-43D9-96D3-B91AF1BC9A01', name)
                        self.assertNotIn('lib/arm64-v8a/libamapgpu.so', apk.namelist())

                        entries = json.loads(apk.read('assets/runtime-manifest.json'))
                        self.check_guest_products(apk, entries)
                        self.assertIn("System/Library/Extensions/IOHIDFamily.kext/PlugIns/IOHIDLib.plugin/Info.plist", entries)
                        virtual = 'Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/'
                        self.assertTrue(entries[virtual + 'VirtualAudio']['mode'] & 0o111)
                        self.assertIn(virtual + 'Info.plist', entries)
                        self.assertIn('Library/Audio/Tunings/AID8008/VAD/graph_configurations.plist', entries)
                        self.assertIn('Library/Audio/Tunings/AID8008/HAL/speaker_hal.dspg', entries)
                        hal = 'System/Library/Audio/Plug-Ins/HAL/'
                        driver = hal + 'RuntimeAudio.driver/'
                        self.assertIn(driver + 'Info.plist', entries)
                        self.assertTrue(entries[driver + 'RuntimeAudio']['mode'] & 0o111)
                        self.assertNotIn(hal + 'BTAudioHALPlugin.driver/Info.plist', entries)
                        self.assertNotIn('usr/local/bin/native-audio', entries)
                        self.assertFalse(any(name.endswith('.ipa') for name in apk.namelist()))
                        self.assertIn('System/Library/xpc/launchd.plist', entries)
                        self.assertIn('usr/local/share/runtime/providers.plist', entries)
                        self.assertIn('usr/local/bin/runtime-manager', entries)
                        self.assertIn('usr/local/bin/runtime-services', entries)
                        self.assertNotIn('usr/local/lib/libRuntimeLocation.dylib', entries)
                        self.assertNotIn('usr/local/lib/libRuntimeApplication.dylib', entries)
                        self.assertNotIn('assets/runtime-files/f-usr/f-local/f-lib/f-libRuntimeApplication.dylib.rtd', apk.namelist())
                        self.assertNotIn('assets/libRuntimeApplication.dylib', apk.namelist())
                        self.assertIn('Applications/CarPlay.app/CarPlay', entries)
                        for name in ('launch-backboard', 'launch-wireless', 'launch-diagnostic', 'launch-display', 'launch-input', 'runtime-carplay', 'runtime-board-xpc', 'runtime-carplay-prompt', 'runtime-acc-transport'):
                            self.assertNotIn('usr/local/bin/' + name, entries)
                        self.assertNotIn('private/var/tmp/runtime-applications.plist', entries)
                        self.assertNotIn('usr/local/bin/runtime-trustd', entries)
                        self.assertNotIn('usr/local/bin/idroid-dns', entries)
                        self.assertNotIn('usr/libexec/MobileGestaltHelper', entries)
                        self.assertIn('usr/local/libexec/runtime-ea-consumer.app/runtime-ea-consumer', entries)
                        for name in ('RuntimeTrust', 'idroid-dns', 'runtime-board-xpc', 'MobileGestaltHelper',
                                     'runtime-carplay-prompt', 'runtime-acc-transport'):
                            self.assertNotIn('assets/' + name, apk.namelist())
                        raw = {name.removeprefix('assets/') for name in apk.namelist()
                               if name.startswith('assets/') and not name.endswith('/')
                               and name != 'assets/runtime-manifest.json'
                               and not name.startswith('assets/runtime-files/')}
                        if variant == 'debug':
                            self.assertEqual(raw, {'RuntimeManager', 'RuntimeServices',
                                                   'RuntimeDisplay', 'RuntimeRender', 'runtime-carplay', 'NativeLocation', 'NativeMotion'})
                            for name in raw:
                                self.assertGreater(apk.getinfo('assets/' + name).file_size, 0)
                        else:
                            self.assertEqual(raw, set())
                        for name in apk.namelist():
                            if name.startswith('assets/runtime-files/') and not name.endswith('/'):
                                self.assertTrue(name.endswith('.rtd'), name)
