# SPDX-License-Identifier: GPL-3.0-or-later
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest


class GpuDisplayLaunch(unittest.TestCase):
    def resume(self, capture=False, relay=True):
        repo = Path(__file__).resolve().parents[2]
        with TemporaryDirectory() as fixture:
            directory = Path(fixture)
            (directory / "device-root").write_text(
                "/data/local/tmp/iosruntime-androidruntime-backboard.fixture\n"
            )
            adb = directory / "adb"
            adb.write_text('''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["ADB_TEST_LOG"], "a") as out:
    out.write(json.dumps(sys.argv[1:]) + "\\n")
command = sys.argv[-1]
if command == "pm path dev.androidruntime.ikernel":
    print("package:/data/app/runtime/base.apk")
elif command.startswith("test -x ") and os.environ["ADB_TEST_RELAY"] == "0":
    sys.exit(1)
elif command.startswith("mktemp -d "):
    print("/data/local/tmp/iosruntime-androidruntime-backboard.fixture/live.fixture")
elif "nohup bin/gpu-host" in command:
    print("24680")
elif command == "cat /proc/net/unix":
    print("@androidruntime-amap")
''')
            adb.chmod(0o755)
            log = directory / "adb.jsonl"
            command = ["bash", str(repo / "scripts/resume-amap.sh"), str(directory)]
            if capture:
                command.append("--capture-only")
            result = subprocess.run(command, env={
                **os.environ,
                "ANDROID_SERIAL": "fixture",
                "ANDROIDRUNTIME_PANEL_PORT": "39774",
                "ADB_TEST_LOG": str(log),
                "ADB_TEST_RELAY": "1" if relay else "0",
                "PATH": f"{directory}{os.pathsep}{os.environ['PATH']}",
            }, text=True, capture_output=True)
            calls = [json.loads(line) for line in log.read_text().splitlines()]
            return result, calls

    def test_viewer_starts_gpu_display_and_retains_guest_services(self):
        result, calls = self.resume()
        self.assertEqual(result.returncode, 0, result.stderr)
        host = next(call[-1] for call in calls if "nohup bin/gpu-host" in call[-1])
        self.assertIn("--display 'run-as dev.androidruntime.ikernel /data/app/runtime/lib/arm64/libdisplayrelay.so'", host)
        self.assertIn("--mode 1170x2532", host)
        self.assertTrue(any("NativePanelActivity --ei panel_port '39774'" in call[-1] for call in calls))
        guest = next(call[-1] for call in calls if "./ikernel --pid 1" in call[-1])
        self.assertIn("--gpu-only AMapiPhone --gpu-only backboardd", guest)
        self.assertIn("runtime-trustd", guest)
        self.assertIn("--panel-port '39774'", guest)

    def test_capture_only_keeps_pixel_capture_without_viewer(self):
        result, calls = self.resume(capture=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        host = next(call[-1] for call in calls if "nohup bin/gpu-host" in call[-1])
        self.assertNotIn("--display", host)
        self.assertFalse(any("NativePanelActivity" in call[-1] for call in calls))

    def test_missing_packaged_relay_stops_before_launch(self):
        result, calls = self.resume(relay=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("libdisplayrelay.so", result.stderr)
        self.assertFalse(any("nohup bin/gpu-host" in call[-1] for call in calls))
        self.assertFalse(any("push" in call for call in calls))


if __name__ == "__main__":
    unittest.main()
