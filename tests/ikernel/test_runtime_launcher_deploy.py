# SPDX-License-Identifier: GPL-3.0-or-later
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class RuntimeDeployment(unittest.TestCase):
    def deploy(self, fail, script='scripts/deploy-runtime.sh', *args):
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            adb = directory / 'adb'
            adb.write_text('''#!/usr/bin/env python3
import os, sys
with open(os.environ['ADB_LOG'], 'a') as out:
    out.write(' '.join(sys.argv[1:]) + '\\n')
if 'install' in sys.argv and os.environ['FAIL_INSTALL'] == '1':
    sys.exit(1)
''')
            adb.chmod(0o755)
            log = directory / 'adb.log'
            result = subprocess.run(['bash', str(repo / script), *args],
                env={**os.environ, 'PATH': str(directory) + os.pathsep + os.environ['PATH'],
                     'ANDROID_SERIAL': 'fixture', 'FAIL_INSTALL': str(int(fail)), 'ADB_LOG': str(log)},
                capture_output=True, text=True)
            return result, log.read_text()

    def test_failed_install_does_not_launch_or_report_success(self):
        result, calls = self.deploy(True)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('am start', calls)
        self.assertNotIn('已安装', result.stdout)

    def test_install_then_launch_without_external_firmware_copy(self):
        result, calls = self.deploy(False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLess(calls.index('install -r'), calls.index('am start'))
        self.assertNotIn('tar ', calls)
        self.assertIn('RuntimeHomeActivity', calls)
        self.assertNotIn('NativePanelActivity', calls)

    def test_panel_installs_and_starts_once_without_device_staging(self):
        result, calls = self.deploy(False, 'guest/runtime-render/test-backboard.sh',
                                    '--external-scene', '--show-panel')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls.count('install -r'), 1)
        self.assertEqual(calls.count('am start'), 1)
        self.assertNotIn('push ', calls)
