# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
import io
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    'prepare_resources', Path(__file__).resolve().parents[2] / 'scripts/prepare-resources.py')
resources = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resources)


class PrepareResourcesTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.folder = Path(self.temporary.name)
        self.images = self.folder / 'images'
        self.images.mkdir()
        self.write_manifest()
        for name in (resources.OS_IMAGE, resources.CRYPTEX_IMAGE, resources.DEVICE_TREE):
            (self.images / name).write_bytes(b'image')
        self.commands = []

    def write_manifest(self, build='24B156', models=('iPhone14,7',)):
        (self.images / 'BuildManifest.plist').write_bytes(plistlib.dumps({
            'ProductBuildVersion': build, 'SupportedProductTypes': list(models)}))

    def fake_run(self, *args):
        self.commands.append(tuple(map(str, args)))
        command = args[1]
        if command == 'extract':
            manifest, image, destination = map(Path, args[3:])
            for relative in manifest.read_text().splitlines():
                if not relative or relative.startswith('#'):
                    continue
                target = destination / relative
                file_path = (relative.startswith(('usr/lib/', 'usr/libexec/', 'usr/sbin/'))
                             or relative.endswith(('.plist', '.dylib'))
                             or relative.endswith('/PlugInKitDaemon'))
                if not file_path:
                    target.mkdir(parents=True, exist_ok=True)
                    target /= 'fixture'
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(image.name + ':' + relative)
        elif command == 'cache':
            cache = Path(args[2])
            self.assertTrue((cache / 'fixture').is_file())
            (cache / 'prepared').write_text('cache')
        elif command == 'registry':
            root = Path(args[3])
            cache = root / 'System/Cryptexes/OS/System/Library/Caches/com.apple.dyld'
            self.assertTrue((cache / 'prepared').is_file())
            registry = root / 'System/Library/Caches/idroid/registry.bin'
            registry.parent.mkdir(parents=True)
            registry.write_bytes(b'registry')

    def test_prepare_creates_runtime_inputs_and_resolves_cryptex_links(self):
        staging = self.folder / 'staging'
        with patch.object(resources, 'run', side_effect=self.fake_run):
            root, carplay = resources.prepare(self.images, staging, Path('fwprep'))
        self.assertEqual(root, staging / 'firmware/root')
        self.assertEqual(carplay, staging / 'carplay')
        self.assertTrue((root / 'usr/lib/dyld').is_file())
        self.assertTrue((root / 'System/Library/xpc/launchd.plist').is_file())
        self.assertEqual((root / 'System/Library/Caches/idroid/registry.bin').read_bytes(), b'registry')
        for source, destination in resources.CARPLAY_PATHS.items():
            target = carplay / destination
            self.assertTrue(target.exists(), destination)
            self.assertFalse((root / source).exists(), source)
        for relative in resources.CARPLAY_RESOURCES:
            self.assertTrue((carplay / 'resources' / relative / 'fixture').is_file(), relative)
        for relative in resources.CRYPTEX_LINKS:
            link = root / relative
            self.assertTrue(link.is_symlink(), relative)
            self.assertEqual(link.resolve(), (root / 'System/Cryptexes/OS' / relative).resolve())
            self.assertTrue((link / 'fixture').is_file(), relative)
        self.assertEqual([command[1] for command in self.commands],
                         ['extract', 'extract', 'cache', 'registry'])

    def test_wrong_build_or_model_is_rejected_before_extraction(self):
        for build, models in (('other', ('iPhone14,7',)), ('24B156', ('iPad14,1',))):
            with self.subTest(build=build, models=models):
                self.write_manifest(build, models)
                with patch.object(resources, 'run') as run:
                    with self.assertRaises(ValueError):
                        resources.prepare(self.images, self.folder / 'staging', Path('fwprep'))
                run.assert_not_called()

    def test_each_missing_image_is_rejected_before_extraction(self):
        for name in (resources.OS_IMAGE, resources.CRYPTEX_IMAGE, resources.DEVICE_TREE):
            with self.subTest(name=name):
                image = self.images / name
                image.unlink()
                with patch.object(resources, 'run') as run:
                    with self.assertRaises(FileNotFoundError):
                        resources.prepare(self.images, self.folder / 'staging', Path('fwprep'))
                run.assert_not_called()
                image.write_bytes(b'image')

    def make_outputs(self, output, content):
        for name in ('firmware/root', 'carplay'):
            target = output / name
            target.mkdir(parents=True)
            (target / 'fixture').write_text(content)

    def test_failed_extraction_preserves_existing_outputs(self):
        output = self.folder / 'output'
        self.make_outputs(output, 'original')

        def fail_extract(*args):
            if len(args) > 1 and args[1] == 'extract':
                destination = Path(args[-1])
                destination.mkdir(parents=True)
                (destination / 'partial').write_text('incomplete')
                raise subprocess.CalledProcessError(1, list(map(str, args)))

        with patch.object(resources, 'run', side_effect=fail_extract), \
                patch('sys.argv', ['prepare-resources.py', '--images', str(self.images),
                                   '--output', str(output), '--replace']), \
                patch('sys.stderr', new_callable=io.StringIO):
            self.assertEqual(resources.main(), 1)
        for name in ('firmware/root', 'carplay'):
            self.assertEqual((output / name / 'fixture').read_text(), 'original')
        self.assertEqual(list(output.glob('.prepare-resources-*')), [])

    def test_publish_requires_replace_without_partial_changes(self):
        staging, output = self.folder / 'staging', self.folder / 'output'
        self.make_outputs(staging, 'new')
        (output / 'carplay').mkdir(parents=True)
        (output / 'carplay/fixture').write_text('original')
        with self.assertRaises(FileExistsError):
            resources.publish(staging, output, False)
        self.assertFalse((output / 'firmware/root').exists())
        self.assertEqual((output / 'carplay/fixture').read_text(), 'original')
        self.assertEqual((staging / 'firmware/root/fixture').read_text(), 'new')

    def test_replace_only_publishes_root_and_carplay(self):
        staging, output = self.folder / 'staging', self.folder / 'output'
        self.make_outputs(staging, 'new')
        self.make_outputs(output, 'original')
        for relative in ('firmware/downloads/restore.ipsw', 'gpu/driver/library.so'):
            target = output / relative
            target.parent.mkdir(parents=True)
            target.write_text('keep')
        resources.publish(staging, output, True)
        for name in ('firmware/root', 'carplay'):
            self.assertEqual((output / name / 'fixture').read_text(), 'new')
            self.assertFalse((staging / name).exists())
        for relative in ('firmware/downloads/restore.ipsw', 'gpu/driver/library.so'):
            self.assertEqual((output / relative).read_text(), 'keep')


if __name__ == '__main__':
    unittest.main()
