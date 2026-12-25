# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == 'darwin', '需要 macOS Foundation')
class AccStreamLifecycleTest(unittest.TestCase):
    def test_native_endpoints_follow_incoming_stream_generations(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / 'acc-stream'
            protocol = Path(directory) / 'protocol.o'
            subprocess.run(['xcrun', 'clang', '-c', str(ROOT / 'app/src/main/cpp/kernel/hostlink/protocol.c'),
                            '-o', str(protocol)], check=True)
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fblocks',
                            str(ROOT / 'tests/ikernel/acc-stream-lifecycle.m'),
                            str(protocol), '-framework', 'Foundation', '-o', str(executable)], check=True)
            subprocess.run([str(executable)], check=True, timeout=12)


if __name__ == '__main__':
    unittest.main()
