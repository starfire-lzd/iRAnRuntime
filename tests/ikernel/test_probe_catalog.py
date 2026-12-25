# SPDX-License-Identifier: GPL-3.0-or-later
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ProbeCatalogTest(unittest.TestCase):
    def test_probe_applications_use_the_normal_catalog_and_keep_plain_apps(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            app = '/private/var/containers/Bundle/Application/ONE/Plain.app/Plain'
            extra = '/private/var/containers/Bundle/Application/TWO/Other.app/Other'
            (work / 'launch.json').write_text(json.dumps({'bundle_id': 'dev.plain', 'app': app,
                                                         'env': {'HOME': '/private/var/mobile/Containers/Data/Application/ONE'}}))
            (work / 'extra-launch-8.json').write_text(json.dumps({'bundle_id': 'dev.other', 'app': extra,
                                                                  'env': {'HOME': '/private/var/mobile/Containers/Data/Application/TWO'}}))
            info = work / 'bundle' / str(Path(app).parent).lstrip('/') / 'Info.plist'
            info.parent.mkdir(parents=True)
            info.write_bytes(plistlib.dumps({'CFBundleDisplayName': '普通应用', 'CFBundleShortVersionString': '2.4'}))
            output = work / 'runtime-users.json'
            subprocess.run(['python3', str(ROOT / 'scripts/prepare-probe-catalog.py'), str(work), str(output)], check=True)
            records = json.loads(output.read_text())
            self.assertEqual([item['id'] for item in records], ['dev.plain', 'dev.other'])
            self.assertEqual(records[0], {'id': 'dev.plain', 'name': '普通应用', 'version': '2.4',
                                         'path': str(Path(app).parent),
                                         'container': '/private/var/mobile/Containers/Data/Application/ONE',
                                         'executable': 'Plain', 'bundle': 'Plain.app'})
            self.assertNotIn('Entitlements', records[0])
            (work / 'launch.json').write_text(json.dumps({'bundle_id': 'com.apple.CarPlayApp',
                'app': '/Applications/CarPlay.app/CarPlay', 'env': {'HOME': '/private/var/mobile'}}))
            subprocess.run(['python3', str(ROOT / 'scripts/prepare-probe-catalog.py'), str(work), str(output)], check=True)
            self.assertEqual([item['id'] for item in json.loads(output.read_text())], ['dev.other'])

    def test_probe_entry_points_do_not_build_or_launch_guest_launchers(self):
        for relative in ('scripts/resume-app.sh', 'guest/runtime-render/test-backboard.sh',
                         'tests/ikernel/test-trust-service.sh', 'tests/ikernel/test-location-service.sh'):
            source = (ROOT / relative).read_text()
            self.assertIn('/usr/local/bin/runtime-manager', source, relative)
            self.assertNotIn('generate-runtime-launcher', source, relative)
            self.assertNotIn('/usr/local/bin/launch-backboard', source, relative)
            self.assertNotIn('--provider-no-args', source, relative)
        for relative in ('tools/ikernel/test-runtime.sh', 'tools/ikernel/test-preferences.sh', 'tools/ikernel/run-ipa'):
            source = (ROOT / relative).read_text()
            self.assertIn('/usr/local/bin/runtime-manager', source, relative)
            self.assertNotIn('--provider-no-args', source, relative)
            self.assertNotIn('--provider-persona', source, relative)
            self.assertNotIn('--app-persona', source, relative)
        for relative in ('scripts/resume-app.sh', 'guest/runtime-render/test-backboard.sh',
                         'tests/ikernel/test-trust-service.sh', 'tests/ikernel/test-location-service.sh',
                         'tools/ikernel/test-runtime.sh', 'tools/ikernel/test-preferences.sh', 'tools/ikernel/run-ipa'):
            source = (ROOT / relative).read_text()
            self.assertIn(':app:buildRuntimeServices', source, relative)
            self.assertIn('app/build/generated/guest/assets/RuntimeServices', source, relative)
            self.assertIn('runtime-services', source, relative)
        harness = (ROOT / 'guest/runtime-render/test-backboard.sh').read_text()
        self.assertIn('guest_binaries=("$output/runtime-manager" "$output/runtime-services")', harness)
        trust = (ROOT / 'tests/ikernel/test-trust-service.sh').read_text()
        self.assertIn('$base/root/usr/local/bin/runtime-services', trust)
        self.assertNotIn('runtime-trustd', trust)
        self.assertIn('/System/Library/xpc/launchd.plist', harness)
        self.assertIn('/usr/local/share/runtime/providers.plist', harness)
        self.assertIn('--probe-exec /usr/local/bin/network-probe', harness)
        self.assertIn('IOSRUNTIME_PROVIDERS_PLIST', harness)
        self.assertIn('--probe-app', harness)
        self.assertNotIn('launch.c', harness)
        self.assertNotIn('dlopen(', (ROOT / 'tests/ikernel/location-service.m').read_text())


if __name__ == '__main__':
    unittest.main()
