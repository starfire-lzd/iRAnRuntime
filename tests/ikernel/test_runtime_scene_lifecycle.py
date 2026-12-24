# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation and CoreGraphics")
class RuntimeSceneLifecycle(unittest.TestCase):
    def test_activation_order_and_independent_viewports(self):
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "scene-lifecycle"
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                            "-framework", "Foundation", "-framework", "CoreGraphics",
                            str(REPO / "tests/ikernel/runtime-scene-lifecycle.m"), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=10)

    def test_empty_catalog_and_control_requests(self):
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "scene-control"
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                            "-framework", "Foundation",
                            str(REPO / "tests/ikernel/runtime-scene-control.m"),
                            str(REPO / "guest/runtime-scene-host/control-protocol.c"),
                            str(REPO / "guest/ipc/unix.c"), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=10)

    def test_native_process_exit_reclaims_all_display_scenes(self):
        source = (REPO / "guest/runtime-scene-host/main.m").read_text()
        callback = source[source.index("- (void)processManager:(id)manager didRemoveProcess:"):
                          source.index("- (void)workspace:")]
        self.assertIn("current.state != RB_EXITED", callback)
        self.assertIn("releaseProcessScenes(self, pid, generation)", callback)
        operation = source[source.index('if ([op isEqualToString:@"process-exited"])'):
                           source.index('if ([op isEqualToString:@"set-secondary"])')]
        self.assertIn("releaseProcessScenes(host, pid, generation)", operation)
        cleanup = source[source.index("static void releaseProcessScenes(RuntimeSceneHost *host, pid_t pid, uint32_t generation) {"):
                         source.index("static void failSecondaryScene(")]
        for slot in ("secondary", "pendingSecondary", "carplay", "pendingCarPlay"):
            self.assertIn(f"host.{slot}.process.pid == pid", cleanup)
            self.assertIn(f"host.{slot}.process.generation == generation", cleanup)
            self.assertIn(f"host.{slot} = nil", cleanup)

    def test_service_boot_does_not_reserve_a_first_application(self):
        source = (REPO / "guest/runtime-scene-host/main.m").read_text()
        configure = source[source.index("static BOOL configureSystemShell(void)"):source.index("int main(int argc")]
        self.assertNotIn("rb_call(", configure)
        main = source[source.index("int main(int argc"):]
        service_main = main[main.index("if (argc != 1)"):]
        self.assertNotIn("argv[2]", service_main)
        self.assertNotIn("--default-shell", main)
        self.assertNotIn("activateForegroundScene(", main)
        self.assertLess(main.index("startSceneControl("), main.index("initializeNativeWorkspace(host)"))
        self.assertIn("[[managerClass sharedInstance] addObserver:host]", main)
