# SPDX-License-Identifier: GPL-3.0-or-later
import gzip
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('runtime_packager', Path(__file__).resolve().parents[2] / 'scripts/package-runtime-assets.py')
packager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packager)


class RuntimeAssetPackaging(unittest.TestCase):
    def test_unchanged_files_are_not_recompressed_and_updates_replace_payload(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            source = base / 'library'
            source.write_bytes(b'old library')
            output = base / 'assets'
            output.mkdir()
            sources = {'usr/lib/library': source}
            packager.package_files(sources, output)
            payload = output / 'runtime-files/f-usr/f-lib/f-library.rtd'
            before = payload.stat().st_mtime_ns
            packager.package_files(sources, output)
            self.assertEqual(payload.stat().st_mtime_ns, before)
            self.assertEqual(gzip.decompress(payload.read_bytes()), b'old library')
            info = source.stat()
            source.write_bytes(b'new library')
            os.utime(source, ns=(info.st_atime_ns, info.st_mtime_ns + 1000000))
            packager.package_files(sources, output)
            self.assertEqual(gzip.decompress(payload.read_bytes()), b'new library')
            packager.package_files({}, output)
            self.assertFalse(payload.exists())
            self.assertEqual(json.loads((output / 'runtime-manifest.json').read_text()), {})

    def test_upgrade_replaces_system_identities_without_resetting_user_preferences(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sample = root / 'fixture'
            sample.write_bytes(b'value')
            managed = ['private/etc/passwd', 'private/etc/master.passwd', 'private/etc/group',
                       'private/var/tmp/runtime-applications.plist']
            preference = 'private/var/mobile/Library/Preferences/example.plist'
            packager.package_files(dict.fromkeys(managed + [preference], sample), root)
            entries = json.loads((root / 'runtime-manifest.json').read_text())
            for name in managed:
                self.assertNotIn('seed', entries[name])
            self.assertTrue(entries[preference]['seed'])

    def test_symlink_is_recorded_without_copying_its_target(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            source = base / 'link'
            source.symlink_to('../../System/library')
            output = base / 'assets'
            output.mkdir()
            packager.package_files({'usr/lib/link': source}, output)
            entry = json.loads((output / 'runtime-manifest.json').read_text())['usr/lib/link']
            self.assertEqual(entry['kind'], 'link')
            self.assertEqual(entry['target'], '../../System/library')
            self.assertFalse((output / 'runtime-files').exists())
