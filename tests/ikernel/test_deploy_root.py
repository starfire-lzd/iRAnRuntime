# SPDX-License-Identifier: GPL-3.0-or-later
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest


class DeployRoot(unittest.TestCase):
    def package_commands(self, mode, *options):
        deploy = Path(__file__).resolve().parents[2] / "tools/ikernel/deploy-root.sh"
        with TemporaryDirectory() as fixture:
            directory = Path(fixture)
            kernel = directory / "ikernel"
            kernel.touch()
            log = directory / "adb.log"
            adb = directory / "adb"
            adb.write_text('#!/bin/sh\nprintf "%s\\n" "$@" >> "$ADB_TEST_LOG"\n')
            adb.chmod(0o755)
            result = subprocess.run(
                [str(deploy), mode, "--from-package", "dev.example.firmware", *options],
                env={
                    **os.environ,
                    "ANDROID_SERIAL": "fixture",
                    "ADB_TEST_LOG": str(log),
                    "IKERNEL_BIN": str(kernel),
                    "PATH": f"{directory}{os.pathsep}{os.environ['PATH']}",
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            return log.read_text()

    def test_package_import_includes_icu_in_shell_and_private_roots(self):
        roots = {
            "shell": "/data/local/tmp/iosruntime-ikernel",
            "app": "/data/user/0/dev.androidruntime.ikernel/files/iosruntime-ikernel",
        }
        for mode, root in roots.items():
            with self.subTest(mode=mode):
                commands = self.package_commands(mode)
                source = "run-as dev.example.firmware tar -cf - -C files/root usr/lib/dyld usr/share/icu"
                extractor = "tar" if mode == "shell" else "run-as dev.androidruntime.ikernel tar"
                destination = f"{extractor} -xof - -C {root}.staging/root"
                self.assertIn(source, commands)
                self.assertIn(destination, commands[commands.index(source):])
                self.assertIn(f"mv {root}.staging {root}", commands)
                self.assertNotIn("EventProcessorConfiguration.plist", commands)

    def test_system_resources_include_backboard_hid_configuration_and_plugin(self):
        commands = self.package_commands("shell", "--system-resources")
        registry = "System/Library/Caches/idroid"
        archive = next(line for line in commands.splitlines() if registry in line)
        self.assertIn("run-as dev.example.firmware tar -cf - -C files/root ", archive)
        self.assertIn("System/Library/BackBoard/EventProcessorConfiguration.plist", archive)
        self.assertIn("System/Library/HIDPlugins/ServicePlugins/IOHIDEventServicePlugin.plugin", archive)
        self.assertIn("System/Library/FeatureFlags", archive)
        for framework in ("CoreMaterial", "CoreMaterial3D", "MaterialKit"):
            self.assertIn(f"System/Library/PrivateFrameworks/{framework}.framework", archive)
        self.assertNotIn("private/var", archive)


if __name__ == "__main__":
    unittest.main()
