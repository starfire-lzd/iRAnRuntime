# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import errno
import os
import signal
import plistlib
import time
import sys
import tempfile
import unittest

from test_guest_cmake import GUEST_BUILD_ROOT, guest_cmake_bin

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == 'darwin', 'requires native libxpc and Foundation')
class RuntimeBuiltinsTest(unittest.TestCase):
    def compile_and_run(self, fixture, sources=(), frameworks=('Foundation',)):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / 'check'
            command = ['xcrun', 'clang', '-fblocks', '-O1', str(ROOT / 'tests/ikernel' / fixture)]
            command.extend(str(ROOT / source) for source in sources)
            for framework in frameworks:
                command.extend(['-framework', framework])
            command.extend(['-o', str(binary)])
            compiled = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_services_entitlements_preserve_module_permissions(self):
        merged = plistlib.loads((ROOT / 'guest/runtime-services/entitlements.plist').read_bytes())
        for path in ('guest/runtime-services/dns/idroid-dns.entitlements',
                     'guest/runtime-services/carplay-prompt/entitlements.plist',
                     'guest/runtime-services/acc-transport/runtime-acc-transport.entitlements'):
            for key, value in plistlib.loads((ROOT / path).read_bytes()).items():
                self.assertEqual(merged[key], value, path)

    def test_location_and_motion_business_link_only_into_service_host(self):
        GUEST_BUILD_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=GUEST_BUILD_ROOT) as temporary:
            directory = Path(temporary)
            compiled = subprocess.run(['bash', ROOT / 'guest/build-cmake.sh', guest_cmake_bin(),
                                       directory / 'cmake', directory / 'assets', directory / 'libraries',
                                       'RuntimeManager', 'RuntimeServices'], capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            for component, executable in (('runtime-manager', 'RuntimeManager'),
                                           ('runtime-services', 'RuntimeServices')):
                binary = directory / 'assets' / executable
                symbols = {line.split()[-1] for line in subprocess.check_output(
                    ['xcrun', 'nm', '-g', str(binary)], text=True).splitlines() if line.split()}
                libraries = subprocess.check_output(['xcrun', 'otool', '-L', str(binary)], text=True)
                if component == 'runtime-services':
                    self.assertIn('_runtime_location_start', symbols)
                    self.assertIn('_runtime_location_stop', symbols)
                    for name in ('_runtime_text_start', '_runtime_text_stop', '_runtime_permissions_start', '_runtime_permissions_stop', '_runtime_motion_start', '_runtime_motion_stop',
                                 '_runtime_motion_source_start', '_runtime_motion_source_stop'):
                        self.assertIn(name, symbols)
                    self.assertIn('/CoreLocation.framework/CoreLocation', libraries)
                else:
                    self.assertNotIn('_runtime_location_start', symbols)
                    self.assertNotIn('_runtime_location_stop', symbols)
                    for name in ('_runtime_text_start', '_runtime_text_stop', '_runtime_permissions_start', '_runtime_permissions_stop', '_runtime_motion_start', '_runtime_motion_stop',
                                 '_runtime_motion_source_start', '_runtime_motion_source_stop'):
                        self.assertNotIn(name, symbols)
                    self.assertNotIn('/CoreLocation.framework/CoreLocation', libraries)

    def test_builtin_dispatch_and_ordered_shutdown(self):
        self.compile_and_run('builtin-dispatch.m', ['guest/runtime-services/builtins.m'])

    def test_trust_cancel_and_request_translation(self):
        self.compile_and_run('trust-module.m', ['guest/ipc/unix.c', 'guest/xpc/listener.c'])

    def build_service_host(self, root):
        binary = root / 'runtime-services'
        result = subprocess.run([
            'xcrun', 'clang', '-fblocks', '-O1', '-framework', 'Foundation',
            str(ROOT / 'guest/runtime-services/main.m'),
            str(ROOT / 'guest/runtime-services/builtins.m'),
            str(ROOT / 'tests/ikernel/runtime-services-host.m'), '-o', str(binary),
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return binary

    def wait_log(self, process, log, ready):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            content = log.read_text()
            if ready(content):
                return content
            self.assertIsNone(process.poll(), content)
            time.sleep(.01)
        self.fail(log.read_text())

    def test_host_signals_restart_only_dns_and_stop_reverse(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            binary = self.build_service_host(root)
            log = root / 'host.log'
            with log.open('w') as output:
                process = subprocess.Popen([str(binary)], stderr=output)
                try:
                    self.wait_log(process, log, lambda text: all('start:' + name in text for name in ('dns', 'trust', 'board', 'gestalt', 'location', 'motion', 'permissions', 'text')))
                    self.assertNotIn('start:prompt', log.read_text())
                    self.assertNotIn('start:acc', log.read_text())
                    os.kill(process.pid, signal.SIGUSR1)
                    content = self.wait_log(process, log, lambda text: text.count('start:dns') == 2)
                    self.assertEqual(content.count('stop:dns'), 1)
                    self.assertNotIn('stop:trust', content)
                    self.assertNotIn('stop:motion', content)
                    os.kill(process.pid, signal.SIGTERM)
                    self.assertEqual(process.wait(timeout=4), 0, log.read_text())
                    stops = [line for line in log.read_text().splitlines() if line.startswith('stop:')]
                    self.assertEqual(stops, ['stop:dns', 'stop:text', 'stop:permissions', 'stop:motion', 'stop:location', 'stop:gestalt', 'stop:board', 'stop:trust', 'stop:dns'])
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait()

    def test_host_shutdown_has_deadline(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            binary = self.build_service_host(root)
            log = root / 'host.log'
            with log.open('w') as output:
                process = subprocess.Popen([str(binary)], stderr=output,
                                           env=dict(os.environ, RUNTIME_TEST_SLOW_DNS_STOP='1'))
                try:
                    self.wait_log(process, log, lambda text: 'start:gestalt' in text)
                    started = time.monotonic()
                    os.kill(process.pid, signal.SIGTERM)
                    self.assertEqual(process.wait(timeout=4), errno.ETIMEDOUT, log.read_text())
                    self.assertLess(time.monotonic() - started, 3.5)
                    self.assertIn('shutdown deadline reached', log.read_text())
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait()

    def test_listener_connection_ownership_and_restart(self):
        self.compile_and_run('xpc-listener.c', ['guest/xpc/listener.c'], frameworks=())

    def test_dns_cancel_and_independent_clients(self):
        self.compile_and_run('dns-module.c', ['guest/xpc/listener.c'], frameworks=('CoreFoundation', 'SystemConfiguration'))


if __name__ == '__main__':
    unittest.main()
