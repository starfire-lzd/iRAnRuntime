# SPDX-License-Identifier: GPL-3.0-or-later
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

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
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / 'libruntime_xpc.a'
            subprocess.run(['bash', ROOT / 'guest/xpc/build.sh', archive], check=True)
            env = dict(os.environ, RUNTIME_XPC_LIBRARY=str(archive))
            bootstrap = {'_bootstrap_dispatch', '_bootstrap_reset'}
            listeners = {'_runtime_xpc_listener_start', '_runtime_dns_start', '_runtime_trust_start',
                         '_runtime_board_start', '_runtime_gestalt_start', '_runtime_acc_start',
                         '_runtime_prompt_start', '_runtime_location_start', '_runtime_motion_start', '_runtime_motion_stop'}
            for name, required, excluded in (
                ('runtime-manager', bootstrap, listeners),
                ('runtime-services', listeners, bootstrap),
            ):
                with self.subTest(name=name):
                    program = Path(tmp) / name
                    subprocess.run(['bash', ROOT / 'guest' / name / 'build.sh', program],
                                   env=env, check=True)
                    symbols = set(subprocess.check_output(
                        ['xcrun', 'nm', '-gjU', program], text=True).splitlines())
                    self.assertFalse(required - symbols, required - symbols)
                    self.assertFalse(excluded & symbols, excluded & symbols)
