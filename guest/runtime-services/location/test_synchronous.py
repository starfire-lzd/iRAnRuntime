# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


@unittest.skipUnless(sys.platform == 'darwin', 'requires Foundation')
class LocationSynchronousTest(unittest.TestCase):
    def test_native_selectors_state_and_connection_lifecycle(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / 'location-synchronous'
            compiled = subprocess.run([
                'xcrun', 'clang', '-fobjc-arc', '-fblocks', '-Wall', '-Wextra', '-Werror',
                '-framework', 'Foundation', '-framework', 'CoreLocation', str(HERE / 'synchronous-check.m'), '-o', str(binary),
            ], capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
