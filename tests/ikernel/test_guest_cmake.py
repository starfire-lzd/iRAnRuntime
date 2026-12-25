# SPDX-License-Identifier: GPL-3.0-or-later
import os
import shutil
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
GUEST_BUILD_ROOT = ROOT / 'build/guest-cmake'


def guest_cmake_bin():
    sdk = os.environ.get('ANDROID_SDK_ROOT') or os.environ.get('ANDROID_HOME')
    if not sdk:
        properties = ROOT / 'local.properties'
        if properties.exists():
            sdk = next((line.removeprefix('sdk.dir=') for line in properties.read_text().splitlines()
                        if line.startswith('sdk.dir=')), None)
    return Path(sdk or Path.home() / 'Library/Android/sdk') / 'cmake/3.22.1/bin'


@unittest.skipUnless(sys.platform == 'darwin', '需要 Xcode 和 iPhoneOS SDK')
class GuestCMakeTest(unittest.TestCase):
    def test_incremental_build(self):
        GUEST_BUILD_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=GUEST_BUILD_ROOT) as temporary:
            root = Path(temporary)
            guest = root / 'guest'
            assets = root / 'assets'
            host = Path('app/src/main/cpp/kernel/hostlink')
            shutil.copytree(ROOT / 'guest', guest)
            for path in [host / 'protocol.c', host / 'protocol.h',
                         Path('tests/ikernel/native-location.m'), Path('tests/ikernel/native-motion.m')]:
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / path, root / path)

            def build(*targets):
                result = subprocess.run(['bash', guest / 'build-cmake.sh', guest_cmake_bin(),
                                         root / 'tree', assets, root / 'archives', *targets],
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                self.assertEqual(result.returncode, 0, result.stdout)
                return result.stdout

            def rebuild(path, expected, objects=None):
                before = {f.name: f.stat().st_mtime_ns for f in binaries}
                with path.open('a') as stream:
                    stream.write('\n')
                log = build('guest_main')
                self.assertEqual({f.name for f in binaries if f.stat().st_mtime_ns != before[f.name]},
                                 set(expected), log)
                if objects is not None:
                    self.assertEqual(log.count('Building '), objects, log)

            def assert_architecture(path, expected):
                architecture = subprocess.check_output(['lipo', '-archs', path], text=True).strip()
                self.assertEqual(architecture, expected, str(path))

            ipc = root / 'archives/ipc/iphoneos-arm64/libruntime_ipc.a'
            ipc_arm64e = root / 'archives/ipc/iphoneos-arm64e/libruntime_ipc.a'
            toolchain = guest / 'cmake/iPhoneOS.cmake'
            configuration = toolchain.read_text()
            toolchain.write_text(configuration.replace('ARCHITECTURES arm64)', 'ARCHITECTURES arm64e)'))
            build('guest_ipc')
            assert_architecture(ipc, 'arm64e')
            toolchain.write_text(configuration)
            build('guest_ipc')
            assert_architecture(ipc, 'arm64')
            assert_architecture(ipc_arm64e, 'arm64e')
            build('video')
            video = assets / 'H264H7.videoencoder'
            self.assertEqual(list(assets.iterdir()), [video])
            self.assertNotIn('encoder.m.o', build('guest_main', 'video'))
            driver = assets / 'RuntimeAudio.driver'
            binaries = [f for f in assets.iterdir() if f.is_file()] + [driver / 'RuntimeAudio']
            self.assertEqual(len(binaries), 12)
            for binary in binaries:
                in_process = binary.suffix in ('.dylib', '.videoencoder') or binary.name == 'RuntimeAudio'
                expected = 'arm64e' if in_process else 'arm64'
                assert_architecture(binary, expected)
            assert_architecture(root / 'archives/xpc/iphoneos-arm64/libruntime_xpc.a', 'arm64')
            commands = subprocess.check_output([guest_cmake_bin() / 'ninja', '-C', root / 'tree/ninja',
                                               '-t', 'commands'], text=True)
            for target in ['RuntimeTouch', 'RuntimeCarPlaySession', 'RuntimeServices',
                           'runtime-scene-host']:
                link = next(line for line in commands.splitlines()
                            if f'CMakeFiles/{target}.dir/' in line
                            and ' -o ' in line and ' -c ' not in line)
                expected_ipc = ipc_arm64e if target in ('RuntimeTouch', 'RuntimeCarPlaySession') else ipc
                self.assertIn(str(expected_ipc), link)
            self.assertIn('no work to do', build('guest_main'))
            services = guest / 'runtime-services'
            rebuild(services / 'device.c', ['RuntimeServices'], 1)
            rebuild(guest / 'ipc/unix.h', ['RuntimeServices', 'runtime-scene-host',
                                           'libRuntimeTouch.dylib', 'libRuntimeCarPlaySession.dylib'])
            rebuild(root / host / 'protocol.h', ['RuntimeServices', 'RuntimeAudio',
                                                 'runtime-scene-host', 'libRuntimeTouch.dylib'])
            rebuild(guest / 'runtime-scene-host/control-protocol.h', ['runtime-scene-host'])
            rebuild(services / 'carplay-prompt/prompt-protocol.h',
                    ['RuntimeServices', 'libRuntimeCarPlaySession.dylib'])
            rights = services / 'entitlements.plist'
            permissions = plistlib.loads(rights.read_bytes())
            permissions.pop(next(iter(permissions)))
            rights.write_bytes(plistlib.dumps(permissions))
            rebuild(rights, ['RuntimeServices'], 0)
            signed = subprocess.check_output(['codesign', '-d', '--entitlements', ':-',
                                              assets / 'RuntimeServices'], stderr=subprocess.DEVNULL)
            self.assertEqual(plistlib.loads(signed), permissions)
            rebuild(guest / 'runtime-scene-host/Info.plist', ['runtime-scene-host'], 0)
            info = guest / 'runtime-audio/Info.plist'
            data = plistlib.loads(info.read_bytes())
            data['CFBundleShortVersionString'] = '2.0'
            info.write_bytes(plistlib.dumps(data))
            rebuild(info, ['RuntimeAudio'], 0)
            self.assertEqual((driver / 'Info.plist').read_bytes(), info.read_bytes())
            subprocess.run(['codesign', '--verify', '--strict', driver], check=True)
            video.unlink()
            self.assertNotIn('Building ', build('guest_main'))
            subprocess.run(['codesign', '--verify', '--strict', video], check=True)

            build('guest_diagnostic', 'RuntimeTrust', 'idroid-dns')
            for name in ['RuntimeDisplay', 'RuntimeRender', 'runtime-carplay', 'NativeLocation',
                         'NativeMotion', 'RuntimeTrust', 'idroid-dns']:
                assert_architecture(assets / name, 'arm64')
