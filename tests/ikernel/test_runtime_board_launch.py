# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]


class RuntimeBoardLaunch(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
    def test_registered_launch_batches_and_exit_cleanup(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / "runtime-board-launch"
            subprocess.run([
                "xcrun", "clang", "-fobjc-arc", "-fblocks", "-framework", "Foundation",
                str(REPO / "tests/ikernel/runtime-board-launch.m"),
                str(REPO / "guest/xpc/listener.c"), "-o", str(binary),
            ], check=True, capture_output=True, text=True)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("PASS runtime board launch routing and process cleanup", result.stdout)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
    def test_service_stop_and_listener_reconstruction(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / "runtime-board-lifecycle"
            subprocess.run([
                "xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                "-framework", "Foundation", str(REPO / "tests/ikernel/runtime-board-lifecycle.m"),
                "-o", str(binary),
            ], check=True, capture_output=True, text=True)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("PASS RuntimeBoard module stop and listener reconstruction", result.stdout)


if __name__ == "__main__":
    unittest.main()
