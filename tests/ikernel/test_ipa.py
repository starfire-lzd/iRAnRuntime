# SPDX-License-Identifier: GPL-3.0-or-later
import os
from pathlib import Path
import plistlib
import struct
from tempfile import TemporaryDirectory
import unittest
from zipfile import ZipFile

from tools.ikernel.ipa import METADATA, stage


class IPAContainers(unittest.TestCase):
    def make_ipa(self, path, bundle_id, version="1", encrypted=False, extra=None, resource="example", flags=0):
        executable = struct.pack("<8I", 0xfeedfacf, 0x100000c, 0, 2, 1, 24, flags, 0)
        executable += struct.pack("<6I", 0x2c, 24, 0, 0, int(encrypted), 0)
        with ZipFile(path, "w") as archive:
            archive.writestr("Payload/Fixture.app/Info.plist", plistlib.dumps({
                "CFBundleIdentifier": bundle_id,
                "CFBundleExecutable": "Fixture",
                "CFBundleVersion": version,
            }))
            archive.writestr("Payload/Fixture.app/Fixture", executable)
            archive.writestr("Payload/Fixture.app/Resources/example.txt", resource)
            if extra:
                archive.writestr("Payload/Fixture.app/" + extra, "invalid")

    def test_repeat_stage_keeps_data_and_separates_apps(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            ipa = root / "fixture.ipa"
            self.make_ipa(ipa, "dev.iosruntime.one")
            result = stage(root, ipa)
            executable = root / result["app"].lstrip("/")
            home = root / result["env"]["HOME"].lstrip("/")
            self.assertEqual(result["env"]["CFFIXED_USER_HOME"], result["env"]["HOME"])
            self.assertEqual(result["env"]["TMPDIR"], result["env"]["HOME"] + "/tmp/")
            self.assertTrue(os.access(executable, os.X_OK))
            self.assertTrue((home / "tmp").is_dir())
            self.assertEqual((executable.parent / "Resources/example.txt").read_text(), "example")
            self.assertEqual(plistlib.loads((home / METADATA).read_bytes())["MCMMetadataIdentifier"],
                             "dev.iosruntime.one")
            document = home / "Documents" / "saved.txt"
            document.write_text("keep")
            original_executable = executable.read_bytes()
            self.assertEqual(stage(root, ipa), result)
            normal_root = root / "normal-profile"
            normal = stage(root, ipa, normal_root)
            self.assertEqual(normal["app"], result["app"])
            self.assertNotEqual(normal["env"]["HOME"], result["env"]["HOME"])
            self.assertEqual(stage(root, ipa, normal_root), normal)
            self.assertTrue((normal_root / normal["env"]["HOME"].lstrip("/") / "Documents").is_dir())
            for change in ({"flags": 1}, {"resource": "updated"}):
                self.make_ipa(ipa, "dev.iosruntime.one", **change)
                with self.assertRaisesRegex(ValueError, "Different bundle"):
                    stage(root, ipa)
                self.assertEqual(executable.read_bytes(), original_executable)
                self.assertEqual((executable.parent / "Resources/example.txt").read_text(), "example")
                self.assertEqual(document.read_text(), "keep")
            self.make_ipa(ipa, "dev.iosruntime.one", version="2")
            with self.assertRaisesRegex(ValueError, "Different bundle"):
                stage(root, ipa)
            self.make_ipa(ipa, "dev.iosruntime.two")
            other = stage(root, ipa)
            self.assertNotEqual(result["app"], other["app"])
            self.assertNotEqual(result["env"]["HOME"], other["env"]["HOME"])
            self.assertEqual(document.read_text(), "keep")

    def test_invalid_input_leaves_no_containers(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            ipa = root / "fixture.ipa"
            self.make_ipa(ipa, "dev.iosruntime.one", encrypted=True)
            with self.assertRaisesRegex(SystemExit, "encrypted"):
                stage(root, ipa)
            self.assertFalse((root / "private").exists())
            self.make_ipa(ipa, "dev.iosruntime.one", extra="../outside")
            with self.assertRaisesRegex(ValueError, "Invalid IPA member"):
                stage(root, ipa)
            self.assertFalse(list(root.rglob(METADATA)))


if __name__ == "__main__":
    unittest.main()
