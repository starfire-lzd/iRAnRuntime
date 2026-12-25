# SPDX-License-Identifier: GPL-3.0-or-later
import pathlib
import platform
import socket
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "build/video"
SOURCE = ROOT / "tests/video"


@unittest.skipUnless(platform.system() == "Darwin", "需要 Darwin Mach 和 CoreVideo")
class VideoServiceTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        OUT.mkdir(parents=True, exist_ok=True)

    def test_mach_ports(self):
        subprocess.run(["clang", "-Wall", "-Werror", SOURCE / "ports.c", "-o", OUT / "ports"], check=True)
        trace = subprocess.run([OUT / "ports"], check=True, timeout=6, text=True, stderr=subprocess.PIPE).stderr
        for index, suffix in enumerate(("compressionsession", "decompressionsession.xpc", "decompressionsession")):
            self.assertIn(f"videocodecd.{suffix} id={100 + index} ", trace)
        for item in ("desc=0 port=", "desc=1 ool=256", "inline=8192 prefix=010203"):
            self.assertEqual(trace.count(item), 3)

    def test_avc_drain(self):
        subprocess.run(["clang", "-fobjc-arc", "-Wall", "-Werror", SOURCE / "decoder.m",
                        "-framework", "Foundation", "-framework", "CoreVideo", "-o", OUT / "decoder"], check=True)
        subprocess.run(["javac", "-d", OUT, SOURCE / "DecoderPeer.java",
                        ROOT / "app/src/main/java/dev/iosruntime/ikernel/AvcProtocol.java"], check=True)
        guest, host = socket.socketpair()
        with guest, host, subprocess.Popen(["java", "-cp", OUT, "dev.iosruntime.ikernel.DecoderPeer"],
                                           stdin=host, stdout=host) as peer:
            host.close()
            try:
                subprocess.run([OUT / "decoder", str(guest.fileno())], pass_fds=(guest.fileno(),),
                               check=True, timeout=5)
                self.assertEqual(peer.wait(timeout=5), 0)
            finally:
                if peer.poll() is None:
                    peer.kill()
