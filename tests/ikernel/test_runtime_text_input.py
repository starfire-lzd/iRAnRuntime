# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
class RuntimeTextInput(unittest.TestCase):
    def test_native_session_editing_and_cleanup(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / "runtime-text-input"
            built = subprocess.run([
                "xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                "-framework", "Foundation", str(ROOT / "tests/ikernel/runtime-text-input.m"),
                str(ROOT / "guest/ipc/unix.c"),
                str(ROOT / "app/src/main/cpp/kernel/hostlink/protocol.c"),
                "-o", str(binary),
            ], capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("PASS native text session", result.stdout)
