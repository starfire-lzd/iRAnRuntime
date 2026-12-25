# SPDX-License-Identifier: GPL-3.0-or-later
import base64
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class IpaArchiveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.compiled = TemporaryDirectory()
        root = Path(cls.compiled.name)
        stub = root / 'org/json/JSONObject.java'
        stub.parent.mkdir(parents=True)
        stub.write_text('''package org.json;
import java.util.LinkedHashMap;
public class JSONObject {
    private final LinkedHashMap<String,Object> values = new LinkedHashMap<>();
    public JSONObject put(String key,Object value) { values.put(key,value); return this; }
    public String getString(String key) { return (String) values.get(key); }
    public Object opt(String key) { return values.get(key); }
}''')
        harness = root / 'Check.java'
        harness.write_text('''package dev.iosruntime.ikernel;
import java.io.File;
import org.json.JSONObject;
public class Check {
    public static void main(String[] args) throws Exception {
        if (args[0].equals("metadata")) {
            IpaArchive.metadata(new File(args[1]), "dev.fixture.app", "fixture-uuid", Integer.parseInt(args[2]));
            return;
        }
        JSONObject info = IpaArchive.inspect(new File(args[1]));
        if (args[0].equals("extract")) {
            IpaArchive.extract(new File(args[1]), info, new File(args[2]));
            return;
        }
        for (String key : new String[] {"id", "name", "version", "executable", "bundle", "location", "motion", "microphone", "bluetooth", "entitlements"}) {
            System.out.println(key + "=" + info.opt(key));
        }
    }
}''')
        subprocess.run(['javac', '-encoding', 'UTF-8', '-d', root, stub, harness,
                        JAVA / 'IpaArchive.java', JAVA / 'IpaPlist.java', JAVA / 'IpaEntitlements.java'], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.compiled.cleanup()

    def run_archive(self, command, *args, success=True, heap=None):
        result = subprocess.run(['java', *(['-Xmx' + heap] if heap else []), '-cp', self.compiled.name, 'dev.iosruntime.ikernel.Check',
                                 command, *map(str, args)], capture_output=True, text=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
        return result

    @staticmethod
    def mach(subtype=0, command=None):
        commands = command or b''
        return struct.pack('<8I', 0xfeedfacf, 0x100000c, subtype, 2,
                           int(bool(commands)), len(commands), 0, 0) + commands

    def ipa(self, path, mach=None, extra=(), binary=False, info=None):
        fields = {'CFBundleIdentifier': 'dev.fixture.app', 'CFBundleExecutable': 'Fixture',
                  'CFBundleName': '测试应用', 'CFBundleVersion': '42',
                  'NSLocationWhenInUseUsageDescription': '定位', 'NSMotionUsageDescription': '  ', 'NSMicrophoneUsageDescription': '录音'}
        fields.update(info or {})
        with ZipFile(path, 'w') as archive:
            archive.writestr('Payload/Fixture.app/Info.plist', plistlib.dumps(
                fields, fmt=plistlib.FMT_BINARY if binary else plistlib.FMT_XML))
            archive.writestr('Payload/Fixture.app/Fixture', self.mach() if mach is None else mach)
            archive.writestr('Payload/Fixture.app/Resources/file.txt', b'content')
            for entry, content in extra:
                archive.writestr(entry, content)

    def test_inspect_xml_and_binary_names_permissions(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            for binary in (False, True):
                ipa = root / 'fixture.ipa'
                self.ipa(ipa, binary=binary)
                values = dict(line.split('=', 1) for line in self.run_archive('inspect', ipa).stdout.splitlines())
                self.assertEqual(values['name'], '测试应用')
                self.assertEqual(values['version'], '42')
                self.assertEqual(values['id'], 'dev.fixture.app')
                self.assertEqual(values['location'], 'true')
                self.assertEqual(values['motion'], 'null')
                self.assertEqual(values['microphone'], 'true')
                self.assertEqual(values['entitlements'], 'null')

    def test_fat_selects_ordinary_arm64_and_rejects_encryption(self):
        with TemporaryDirectory() as temporary:
            ipa = Path(temporary) / 'fixture.ipa'
            thin = self.mach()
            for wide in (False, True):
                width = 32 if wide else 20
                offset = 8 + 2 * width
                table = struct.pack('>II', 0xcafebabf if wide else 0xcafebabe, 2)
                for subtype in (2, 0):
                    table += struct.pack('>IIQQII', 0x100000c, subtype, offset, len(thin), 0, 0) if wide else struct.pack('>IIIII', 0x100000c, subtype, offset, len(thin), 0)
                self.ipa(ipa, mach=table + thin)
                self.run_archive('inspect', ipa)
            for mach, error in ((self.mach(subtype=2), 'arm64e-only'),
                                (self.mach(command=struct.pack('<6I', 0x2c, 24, 0, 0, 1, 0)), 'encrypted Mach-O'),
                                (self.mach(command=struct.pack('<6I', 0x32, 24, 7, 0, 0, 0)), 'iOS device build'),
                                (self.mach(command=struct.pack('<2I', 1, 128)), 'command size'),
                                (struct.pack('>II', 0xcafebabe, 2), 'fat Mach-O table')):
                self.ipa(ipa, mach=mach)
                self.assertIn(error, self.run_archive('inspect', ipa, success=False).stderr)

    def test_extract_modes_and_bundle_local_links(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            ipa = root / 'fixture.ipa'
            helper = ZipInfo('Payload/Fixture.app/Helpers/run')
            helper.create_system = 3
            helper.external_attr = (stat.S_IFREG | 0o700) << 16
            link = ZipInfo('Payload/Fixture.app/Resources/link')
            link.create_system = 3
            link.external_attr = (stat.S_IFLNK | 0o777) << 16
            directory = ZipInfo('Payload/Fixture.app/EmptyDirectory')
            directory.create_system = 3
            directory.external_attr = (stat.S_IFDIR | 0o700) << 16
            self.ipa(ipa, extra=((helper, b'helper'), (link, '../Fixture'), (directory, b'')))
            stage = root / 'stage'
            stage.mkdir()
            previous = os.umask(0o077)
            try:
                self.run_archive('extract', ipa, stage)
            finally:
                os.umask(previous)
            bundle = stage / 'Fixture.app'
            self.assertEqual((bundle / 'Fixture').stat().st_mode & 0o777, 0o755)
            self.assertEqual((bundle / 'Helpers/run').stat().st_mode & 0o777, 0o755)
            self.assertEqual((bundle / 'Resources/file.txt').stat().st_mode & 0o777, 0o644)
            self.assertEqual((bundle / 'Resources').stat().st_mode & 0o777, 0o755)
            self.assertTrue((bundle / 'EmptyDirectory').is_dir())
            self.assertEqual(os.readlink(bundle / 'Resources/link'), '../Fixture')
            self.assertEqual((bundle / 'Resources/link').read_bytes(), self.mach())
            self.assertIn('must be empty', self.run_archive('extract', ipa, stage, success=False).stderr)

    def test_rejects_bundle_escape_members_and_links(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            ipa = root / 'fixture.ipa'
            for index, (name, target) in enumerate((('../outside', None), ('link', '../outside'), ('link', '/tmp/outside'))):
                entry = ZipInfo('Payload/Fixture.app/' + name)
                entry.create_system = 3
                if target is not None:
                    entry.external_attr = (stat.S_IFLNK | 0o777) << 16
                self.ipa(ipa, extra=((entry, target or 'outside'),))
                stage = root / str(index)
                stage.mkdir()
                self.run_archive('extract', ipa, stage, success=False)
                self.assertFalse((stage / 'outside').exists())

    def test_large_signed_executable_under_small_heap(self):
        declared = {'com.apple.developer.associated-domains': ['applinks:example.org']}
        payload = plistlib.dumps(declared)
        signature = struct.pack('>7I', 0xfade0cc0, 28 + len(payload), 1,
                                5, 20, 0xfade7171, 8 + len(payload)) + payload
        signature_offset = 180 * 1024 * 1024
        thin_size = signature_offset + len(signature)
        block = bytes(1024 * 1024)
        with TemporaryDirectory() as temporary:
            ipa = Path(temporary) / 'large.ipa'
            for fat in (False, True):
                with ZipFile(ipa, 'w', compression=ZIP_DEFLATED) as archive:
                    archive.writestr('Payload/Fixture.app/Info.plist', plistlib.dumps({
                        'CFBundleIdentifier': 'dev.fixture.app', 'CFBundleExecutable': 'Fixture'}))
                    with archive.open('Payload/Fixture.app/Fixture', 'w') as executable:
                        if fat:
                            slice_offset = 4 * 1024 * 1024
                            table = struct.pack('>II', 0xcafebabf, 1)
                            table += struct.pack('>IIQQII', 0x100000c, 0, slice_offset, thin_size, 0, 0)
                            executable.write(table)
                            remaining = slice_offset - len(table)
                            while remaining:
                                size = min(remaining, len(block))
                                executable.write(block[:size])
                                remaining -= size
                        header = self.mach(command=struct.pack('<4I', 0x1d, 16, signature_offset, len(signature)))
                        executable.write(header)
                        remaining = signature_offset - len(header)
                        while remaining:
                            size = min(remaining, len(block))
                            executable.write(block[:size])
                            remaining -= size
                        executable.write(signature)
                values = dict(line.split('=', 1) for line in self.run_archive('inspect', ipa, heap='24m').stdout.splitlines())
                self.assertEqual(plistlib.loads(base64.b64decode(values['entitlements'])), declared)

    def test_metadata_classes_roundtrip(self):
        with TemporaryDirectory() as temporary:
            for kind in (1, 2):
                directory = Path(temporary) / str(kind)
                self.run_archive('metadata', directory, kind)
                path = directory / '.com.apple.mobile_container_manager.metadata.plist'
                info = plistlib.loads(path.read_bytes())
                self.assertEqual(info['MCMMetadataIdentifier'], 'dev.fixture.app')
                self.assertEqual(info['MCMMetadataUUID'], 'fixture-uuid')
                self.assertEqual(info['MCMMetadataContentClass'], kind)
                self.assertEqual(info['MCMMetadataSchemaVersion'], 1)
                self.assertEqual(path.stat().st_mode & 0o777, 0o644)
                if kind == 1:
                    self.assertEqual(info['MCMMetadataActiveDPClass'], -1)
                    self.assertEqual(info['MCMMetadataOwnership']['uid'], 33)
                    self.assertEqual(info['MCMMetadataInfo']['com.apple.MobileInstallation.ContentProtectionClass'], -1)
                else:
                    self.assertNotIn('MCMMetadataOwnership', info)
            self.assertIn('class must be 1 or 2', self.run_archive('metadata', Path(temporary) / 'bad', 3, success=False).stderr)


if __name__ == '__main__':
    unittest.main()
