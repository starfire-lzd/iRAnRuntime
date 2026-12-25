# SPDX-License-Identifier: GPL-3.0-or-later
import pathlib
import platform
import subprocess
import unittest


@unittest.skipUnless(platform.system() == "Darwin", "需要 macOS CoreVideo")
class VideoTransportTest(unittest.TestCase):
    def test_host_wire_and_nv12(self):
        root = pathlib.Path(__file__).resolve().parents[2]
        output = root / "build/video/transport/transport-test"
        output.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([
            "xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Werror",
            "-framework", "Foundation", "-framework", "CoreVideo",
            str(root / "tests/video/transport.m"), "-o", str(output),
        ], check=True)
        subprocess.run([str(output)], check=True)
