# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts/download-firmware.py'
spec = importlib.util.spec_from_file_location('download_firmware', SCRIPT)
firmware = importlib.util.module_from_spec(spec)
spec.loader.exec_module(firmware)


class FirmwareDownloadTests(unittest.TestCase):
    @contextmanager
    def serve_archive(self, archive):
        payload = archive.read_bytes()
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                requests.append((self.path, self.headers.get('Range')))
                if self.path != '/restore.ipsw':
                    self.send_error(404)
                    return
                range_header = self.headers.get('Range')
                offset = int(range_header.removeprefix('bytes=').removesuffix('-')) if range_header else 0
                self.send_response(206 if range_header else 200)
                if range_header:
                    self.send_header('Content-Range', f'bytes {offset}-{len(payload) - 1}/{len(payload)}')
                self.send_header('Content-Length', str(len(payload) - offset))
                self.end_headers()
                self.wfile.write(payload[offset:])

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f'http://127.0.0.1:{server.server_port}', requests
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def run_cli(self, output, url):
        return subprocess.run([sys.executable, str(SCRIPT), '--output', str(output), '--url', url],
                              capture_output=True, text=True, timeout=20)

    def make_archive(self, path, build=firmware.BUILD, missing=None):
        with zipfile.ZipFile(path, 'w') as archive:
            for member in firmware.MEMBERS:
                if member == missing:
                    continue
                data = plistlib.dumps({'ProductBuildVersion': build,
                                       'SupportedProductTypes': [firmware.DEVICE]}) if member == 'BuildManifest.plist' else b'image'
                archive.writestr(member, data)

    def test_extract_and_reuse(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            archive, output = base / 'test.ipsw', base / 'downloads'
            self.make_archive(archive)
            firmware.extract_members(archive, output)
            tree = output / 'DeviceTree.d27ap.im4p'
            before = tree.stat().st_mtime_ns
            firmware.extract_members(archive, output)
            self.assertEqual(tree.read_bytes(), b'image')
            self.assertEqual(tree.stat().st_mtime_ns, before)
            self.assertEqual(len(list(output.iterdir())), len(firmware.MEMBERS))

    def test_reject_wrong_build_and_missing_image_before_writing(self):
        for build, missing in [('other', None), (firmware.BUILD, firmware.MEMBERS[1])]:
            with self.subTest(build=build, missing=missing), tempfile.TemporaryDirectory() as directory:
                base = Path(directory)
                archive, output = base / 'test.ipsw', base / 'downloads'
                self.make_archive(archive, build, missing)
                with self.assertRaises((ValueError, KeyError)):
                    firmware.extract_members(archive, output)
                self.assertFalse(output.exists())

    @unittest.skipUnless(shutil.which('curl'), '下载 CLI 需要 curl')
    def test_url_download_extracts_and_existing_ipsw_skips_network(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            source, output = base / 'source.ipsw', base / 'downloads'
            self.make_archive(source)
            with self.serve_archive(source) as (url, requests):
                result = self.run_cli(output, url + '/restore.ipsw')
                self.assertEqual(result.returncode, 0, result.stderr)
                archive = output / f'{firmware.DEVICE}_{firmware.BUILD}_Restore.ipsw'
                self.assertEqual(archive.read_bytes(), source.read_bytes())
                self.assertFalse(archive.with_suffix('.ipsw.part').exists())
                self.assertEqual((output / 'DeviceTree.d27ap.im4p').read_bytes(), b'image')
                self.assertEqual(plistlib.loads((output / 'BuildManifest.plist').read_bytes())[
                    'ProductBuildVersion'], firmware.BUILD)
                self.assertEqual(requests, [('/restore.ipsw', None)])
                # 已下载 IPSW 仍可恢复被删掉的镜像，且不再访问 URL。
                (output / firmware.MEMBERS[1]).unlink()
                reused = self.run_cli(output, url + '/missing.ipsw')
                self.assertEqual(reused.returncode, 0, reused.stderr)
                self.assertEqual((output / firmware.MEMBERS[1]).read_bytes(), b'image')
                self.assertEqual(requests, [('/restore.ipsw', None)])

    @unittest.skipUnless(shutil.which('curl'), '下载 CLI 需要 curl')
    def test_http_404_keeps_partial_without_publishing_ipsw(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            source, output = base / 'source.ipsw', base / 'downloads'
            self.make_archive(source)
            output.mkdir()
            archive = output / f'{firmware.DEVICE}_{firmware.BUILD}_Restore.ipsw'
            partial = archive.with_suffix('.ipsw.part')
            partial.write_bytes(source.read_bytes()[:73])
            with self.serve_archive(source) as (url, requests):
                result = self.run_cli(output, url + '/missing.ipsw')
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn('404', result.stderr)
            self.assertEqual(partial.read_bytes(), source.read_bytes()[:73])
            self.assertFalse(archive.exists())
            self.assertFalse((output / 'BuildManifest.plist').exists())
            self.assertEqual(requests, [('/missing.ipsw', 'bytes=73-')])

    @unittest.skipUnless(shutil.which('curl'), '下载 CLI 需要 curl')
    def test_partial_download_resumes_with_http_range(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            source, output = base / 'source.ipsw', base / 'downloads'
            self.make_archive(source)
            output.mkdir()
            archive = output / f'{firmware.DEVICE}_{firmware.BUILD}_Restore.ipsw'
            partial = archive.with_suffix('.ipsw.part')
            partial.write_bytes(source.read_bytes()[:73])
            with self.serve_archive(source) as (url, requests):
                result = self.run_cli(output, url + '/restore.ipsw')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(requests, [('/restore.ipsw', 'bytes=73-')])
            self.assertEqual(archive.read_bytes(), source.read_bytes())
            self.assertFalse(partial.exists())
            self.assertEqual((output / 'DeviceTree.d27ap.im4p').read_bytes(), b'image')


if __name__ == '__main__':
    unittest.main()
