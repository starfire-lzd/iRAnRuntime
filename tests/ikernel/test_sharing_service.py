# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == 'darwin', '需要 macOS Foundation NSXPC')
class SharingServiceTest(unittest.TestCase):
    def test_discovery_rejection_preserves_prox_transactions(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / 'sharing-transaction'
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fblocks',
                            str(ROOT / 'tests/ikernel/sharing-transaction.m'),
                            '-framework', 'Foundation', '-o', str(executable)], check=True)
            subprocess.run([str(executable)], check=True, timeout=20)


if __name__ == '__main__':
    unittest.main()
