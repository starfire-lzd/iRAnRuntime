# SPDX-License-Identifier: GPL-3.0-or-later
"""HTTP 范围响应、ZIP64 目录和固件断点续传的宿主回归。"""
import http.server
import io
from pathlib import Path
import struct
import subprocess
import tempfile
import threading
import unittest
import zipfile

REPO = Path(__file__).resolve().parents[2]


class FirmwareArchiveTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.work = Path(cls.tmp.name)
        harness = cls.work / 'FirmwareHarness.java'
        harness.write_text('''package dev.iosruntime.ikernel;
import java.io.File;
class FirmwareHarness {
 public static void main(String[] args) throws Exception {
  new FirmwareArchive(args[0], Long.parseLong(args[1]),
    new String[]{"system.aea", "Firmware/tree"}, new long[]{200000, 600})
    .download(new File(args[2]), message -> {});
 }
}''')
        subprocess.run(['javac', '-d', str(cls.work), str(REPO / 'app/src/main/java/dev/iosruntime/ikernel/FirmwareArchive.java'), str(harness)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def setUp(self):
        self.out = tempfile.TemporaryDirectory()
        self.addCleanup(self.out.cleanup)
        archive = io.BytesIO()
        self.system = bytes(range(256)) * 781 + b'\0' * 64
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('system.aea', self.system)
            z.writestr('Firmware/tree', b'abcdef' * 100, compress_type=zipfile.ZIP_DEFLATED)
        data = archive.getvalue()
        # Force the ZIP64 EOCD path used by the 11 GB production IPSW.
        old = data[-22:]
        _, _, _, count, _, cdsize, cdoffset, _ = struct.unpack('<IHHHHIIH', old)
        record = struct.pack('<IQHHIIQQQQ', 0x06064b50, 44, 45, 45, 0, 0, count, count, cdsize, cdoffset)
        locator = struct.pack('<IIQI', 0x07064b50, 0, len(data) - 22, 1)
        self.data = data[:-22] + record + locator + struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, count, count, 0xffffffff, 0xffffffff, 0)
        self.requests = []
        self.mode = 'normal'
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                start, end = map(int, self.headers['Range'][6:].split('-'))
                owner.requests.append((start, end))
                body = owner.data[start:end + 1]
                self.send_response(200 if owner.mode == 'status' else 206)
                shifted = start + (1 if owner.mode == 'range' else 0)
                self.send_header('Content-Range', f'bytes {shifted}-{end}/{len(owner.data)}')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                if owner.mode == 'truncate' and len(body) == 200000:
                    self.wfile.write(body[:12345])
                    self.close_connection = True
                else:
                    self.wfile.write(body)
            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def run_download(self):
        return subprocess.run(['java', '-cp', str(self.work), 'dev.iosruntime.ikernel.FirmwareHarness', f'http://127.0.0.1:{self.server.server_port}/firmware', str(len(self.data)), self.out.name], capture_output=True, text=True)

    def test_zip64_stored_and_deflated_members(self):
        result = self.run_download()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((Path(self.out.name) / 'system.aea').read_bytes(), self.system)
        self.assertEqual((Path(self.out.name) / 'tree').read_bytes(), b'abcdef' * 100)

    def test_partial_download_resumes(self):
        self.mode = 'truncate'
        self.assertNotEqual(self.run_download().returncode, 0)
        part = Path(self.out.name) / 'system.aea.part'
        self.assertEqual(part.stat().st_size, 12345)
        self.mode = 'normal'
        self.requests.clear()
        result = self.run_download()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn((40 + 12345, 40 + 200000 - 1), self.requests)
        self.assertEqual((Path(self.out.name) / 'system.aea').read_bytes(), self.system)

    def test_invalid_status_and_range_leave_no_member(self):
        for mode in ('status', 'range'):
            self.mode = mode
            self.assertNotEqual(self.run_download().returncode, 0)
            self.assertFalse((Path(self.out.name) / 'system.aea').exists())


if __name__ == '__main__':
    unittest.main()
