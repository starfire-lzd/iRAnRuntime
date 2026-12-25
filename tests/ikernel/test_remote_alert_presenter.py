# SPDX-License-Identifier: GPL-3.0-or-later
import pathlib
import platform
import subprocess
import tempfile
import unittest


@unittest.skipUnless(platform.system() == "Darwin", "需要 macOS Foundation NSXPC")
class RemoteAlertPresenterTest(unittest.TestCase):
    def test_anonymous_xpc_lifecycle(self):
        source = pathlib.Path(__file__).with_name("remote-alert-presenter.m")
        with tempfile.TemporaryDirectory() as directory:
            binary = pathlib.Path(directory) / "remote-alert-presenter"
            subprocess.run([
                "xcrun", "clang", "-fobjc-arc", "-fblocks", "-framework", "Foundation",
                str(source), "-o", str(binary),
            ], check=True, capture_output=True, text=True)
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=20)
            self.assertIn("remote alert anonymous XPC: passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
