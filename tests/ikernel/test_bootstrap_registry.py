# SPDX-License-Identifier: GPL-3.0-or-later
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from test_guest_cmake import GUEST_BUILD_ROOT, guest_cmake_bin

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == 'darwin', '需要原生 Mach 端口')
class BootstrapRegistryTest(unittest.TestCase):
    def test_shared_provider_and_independent_rights(self):
        with tempfile.TemporaryDirectory() as tmp:
            program = Path(tmp) / 'registry'
            subprocess.run(['xcrun', 'clang', '-Wall', '-Wextra', '-Werror', '-fblocks',
                            ROOT / 'guest/xpc/bootstrap.c', ROOT / 'tests/ikernel/bootstrap-registry.c',
                            '-o', program], check=True)
            subprocess.run([program], check=True, timeout=10)

    def test_guest_link_boundaries(self):
        GUEST_BUILD_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=GUEST_BUILD_ROOT) as tmp:
            work = Path(tmp)
            assets = work / 'assets'
            subprocess.run(['bash', ROOT / 'guest/build-cmake.sh', guest_cmake_bin(),
                            work / 'cmake', assets, work / 'libraries',
                            'RuntimeManager', 'RuntimeServices'], check=True)
            bootstrap = {'_bootstrap_dispatch', '_bootstrap_reset'}
            listeners = {'_runtime_xpc_listener_start', '_runtime_dns_start', '_runtime_trust_start',
                         '_runtime_board_start', '_runtime_gestalt_start', '_runtime_acc_start',
                         '_runtime_prompt_start', '_runtime_location_start', '_runtime_motion_start', '_runtime_motion_stop'}
            for name, required, excluded in (
                ('RuntimeManager', bootstrap, listeners),
                ('RuntimeServices', listeners, bootstrap),
            ):
                with self.subTest(name=name):
                    program = assets / name
                    symbols = set(subprocess.check_output(
                        ['xcrun', 'nm', '-gjU', program], text=True).splitlines())
                    self.assertFalse(required - symbols, required - symbols)
                    self.assertFalse(excluded & symbols, excluded & symbols)
