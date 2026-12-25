# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
from pathlib import Path
import subprocess
import sys
import unittest

SCRIPT = Path(__file__).with_name("build.py")
spec = importlib.util.spec_from_file_location("compass_build", SCRIPT)
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)


class CompassBuildTests(unittest.TestCase):
    def test_privacy_and_export_keys(self):
        info = build.app_info("example.compass")
        self.assertEqual(info["CFBundleIdentifier"], "example.compass")
        self.assertTrue(info["NSLocationWhenInUseUsageDescription"])
        self.assertTrue(info["NSMotionUsageDescription"])
        self.assertTrue(info["UIFileSharingEnabled"])
        self.assertNotIn("UIBackgroundModes", info)

    def test_incomplete_device_signing_rejected_before_build(self):
        for arguments in (["--sign-identity", "test"], ["--provisioning-profile", "absent.mobileprovision"]):
            result = subprocess.run([sys.executable, str(SCRIPT), *arguments], capture_output=True)
            self.assertEqual(result.returncode, 2)
            self.assertNotIn(b"Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()
