# SPDX-License-Identifier: GPL-3.0-or-later
"""验证安装包图标的通道顺序、预乘透明度和跨行预测。"""
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
import zlib

JAVA = Path(__file__).resolve().parents[2] / 'app/src/main/java/dev/iosruntime/ikernel'


def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class IconTest(unittest.TestCase):
    def test_cgbi(self):
        first = bytes([10, 20, 30, 128])
        second = bytes([22, 32, 42, 180])
        delta = bytes([12, 12, 12, 52])
        zero = bytes(4)
        rows = (b'\0' + first + second + b'\1' + first + delta
                + b'\2' + zero * 2 + b'\3' + bytes([5, 10, 15, 64, 6, 6, 6, 26])
                + b'\4' + zero * 2)
        stream = zlib.compressobj(wbits=-15)
        raw = stream.compress(rows) + stream.flush()
        png = (b'\x89PNG\r\n\x1a\n' + chunk(b'CgBI', bytes(4))
               + chunk(b'IHDR', struct.pack('>IIBBBBB', 2, 5, 8, 6, 0, 0, 0))
               + chunk(b'IDAT', raw[:5]) + chunk(b'IDAT', raw[5:]) + chunk(b'IEND', b''))
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'Probe.java'
            harness.write_text('''package dev.iosruntime.ikernel;
public class Probe {
    public static void main(String[] args) throws Exception {
        ApplePng icon = new ApplePng(System.in.readAllBytes());
        System.out.write(icon.rgba.array());
    }
}''')
            subprocess.run(['javac', '-d', directory, JAVA / 'ApplePng.java', harness], check=True)
            actual = subprocess.check_output(['java', '-cp', directory, 'dev.iosruntime.ikernel.Probe'], input=png)
            self.assertEqual(actual, bytes([30, 20, 10, 128, 42, 32, 22, 180]) * 5)
