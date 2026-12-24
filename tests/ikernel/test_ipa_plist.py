# SPDX-License-Identifier: GPL-3.0-or-later
"""Cross-language plist and signed developer-declaration compatibility."""
import datetime
import pathlib
import plistlib
import shutil
import struct
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
JAVA = ROOT / "app/src/main/java/dev/iosruntime/ikernel"


@unittest.skipUnless(shutil.which("javac") and shutil.which("java"), "requires JDK")
class IpaPlistTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.directory = pathlib.Path(cls.temp.name)
        harness = cls.directory / "PlistCheck.java"
        harness.write_text('''package dev.iosruntime.ikernel;
import java.nio.file.*;
import java.io.InputStream;
public class PlistCheck {
    public static void main(String[] args) throws Exception {
        Path source = Paths.get(args[1]);
        byte[] output;
        if (args[0].equals("entitlements")) {
            try (InputStream input = Files.newInputStream(source)) {
                output = IpaEntitlements.read(input, Files.size(source));
            }
        } else {
            output = IpaPlist.write(IpaPlist.read(Files.readAllBytes(source)));
        }
        if (output != null) Files.write(Paths.get(args[2]), output);
    }
}
''')
        subprocess.run(["javac", "-d", str(cls.directory), str(JAVA / "IpaPlist.java"),
                        str(JAVA / "IpaEntitlements.java"), str(harness)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def invoke(self, payload, mode="plist"):
        source, target = self.directory / "in", self.directory / "out"
        source.write_bytes(payload)
        target.unlink(missing_ok=True)
        subprocess.run(["java", "-cp", str(self.directory), "dev.iosruntime.ikernel.PlistCheck",
                        mode, str(source), str(target)], check=True, capture_output=True)
        return plistlib.loads(target.read_bytes()) if target.exists() else None

    def test_xml_and_binary_roundtrip(self):
        value = {"CFBundleIdentifier": "org.example.demo", "名称": "地图 🚙", "empty": "",
                 "nested": {"array": [True, False, 255, 256, -9, 1.25, b"\x00\xff"]},
                 "date": datetime.datetime(2024, 3, 4, 5, 6, 7), "long": "x" * 300}
        for fmt in (plistlib.FMT_XML, plistlib.FMT_BINARY):
            with self.subTest(format=fmt):
                self.assertEqual(self.invoke(plistlib.dumps(value, fmt=fmt)), value)

    @staticmethod
    def macho(payload=None, der=False):
        header = bytearray(32)
        struct.pack_into("<II", header, 0, 0xfeedfacf, 0x0100000c)
        if payload is None:
            return header
        struct.pack_into("<II", header, 16, 1, 16)
        signature = struct.pack(">7I", 0xfade0cc0, 28 + len(payload), 1,
                                7 if der else 5, 20, 0xfade7172 if der else 0xfade7171,
                                8 + len(payload)) + payload
        return header + struct.pack("<4I", 0x1d, 16, 48, len(signature)) + signature

    def test_xml_developer_declarations_only(self):
        value = {"com.apple.developer.carplay-audio": True,
                 "com.apple.developer.associated-domains": ["applinks:example.org"],
                 "application-identifier": "TEAM.org.example.demo", "get-task-allow": True}
        expected = {k: v for k, v in value.items() if k.startswith("com.apple.developer.")}
        self.assertEqual(self.invoke(self.macho(plistlib.dumps(value)), "entitlements"), expected)
        self.assertIsNone(self.invoke(self.macho(), "entitlements"))
        self.assertIsNone(self.invoke(self.macho(plistlib.dumps({"get-task-allow": True})), "entitlements"))

    @staticmethod
    def der(tag, payload):
        size = len(payload)
        encoded = bytes([size]) if size < 128 else bytes([0x82, size >> 8, size & 255])
        return bytes([tag]) + encoded + payload

    def test_der_legacy_and_versioned(self):
        d = self.der
        pair = lambda key, value: d(0x30, d(0x0c, key.encode()) + value)
        fields = pair("com.apple.developer.enabled", d(1, b"\xff"))
        fields += pair("com.apple.developer.items", d(0x30, d(0x0c, b"one") + d(2, b"\xff")))
        fields += pair("com.apple.developer.date", d(24, b"20240304050607.25Z"))
        fields += pair("com.apple.developer.data", d(4, b"\x00\xff"))
        fields += pair("get-task-allow", d(1, b"\xff"))
        expected = {"com.apple.developer.enabled": True, "com.apple.developer.items": ["one", -1],
                    "com.apple.developer.date": datetime.datetime(2024, 3, 4, 5, 6, 7, 250000),
                    "com.apple.developer.data": b"\x00\xff"}
        for payload in (d(0x31, fields), d(0x70, d(2, b"\x01") + d(0xb0, fields))):
            self.assertEqual(self.invoke(self.macho(payload, True), "entitlements"), expected)

    def test_malformed_signature_rejected(self):
        payload = self.macho(plistlib.dumps({"com.apple.developer.enabled": True}))
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke(payload[:-1], "entitlements")


if __name__ == "__main__":
    unittest.main()
