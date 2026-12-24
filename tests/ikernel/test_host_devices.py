# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


class HostDevicesTest(unittest.TestCase):
    def test_owned_device_lifecycle(self):
        with tempfile.TemporaryDirectory() as temporary:
            compile_result = subprocess.run([
                'javac', '-d', temporary, str(JAVA / 'HostDevice.java'), str(JAVA / 'HostDevices.java'),
                str(ROOT / 'tests/ikernel/HostDevicesCheck.java'),
            ], capture_output=True, text=True)
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            result = subprocess.run([
                'java', '-cp', temporary, 'dev.iosruntime.ikernel.HostDevicesCheck',
            ], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
