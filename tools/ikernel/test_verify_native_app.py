# SPDX-License-Identifier: GPL-3.0-or-later
import copy
import json
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest

VERIFY = runpy.run_path(str(Path(__file__).with_name("verify-native-app.py")))
APP = "/private/var/containers/Bundle/Application/fixture/UIKitProbe.app/UIKitProbe"
SCENE = "dev.iosruntime.ikernel.uikit.scene"


class NativeBaseline(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.write("launch.json", json.dumps({"app": APP, "bundle_id": SCENE}))
        self.write("guest-processes.log", "".join(
            f"  posix_spawn {path} -> pid {pid} (host {pid + 100}, task {pid})\n"
            for pid, path in enumerate([APP, *VERIFY["PROCESSES"].values()], 3)
        ))
        self.write("panel-ports", "device=37001 host=55001\n")
        self.write("guest.log", "ikernel: panel link on 127.0.0.1:37001\n" + "  SwapEnd state: ...\n" * 4
                   + "".join(f"[pid 6 fd 2] RuntimeBoardXPC pid={pid} op=handshakeWithRequest: "
                             "result=0 type=RBSHandshakeResponse\n" for pid in (3, 4, 5)))
        self.write("scene-host.log",
                   "RuntimeSceneHost RuntimeBoard foreground pid=3 generation=1 state=2\n"
                   f"RuntimeSceneHost native workspace delegate pid=3 workspace={SCENE} main=1\n"
                   "RuntimeSceneHost native attach pid=3 child=7 child-commit=5 parent=8 "
                   "parent-commit=1 acknowledged=1 rendered=1\n")
        self.write("UIKitProbe.log",
                   "UIKitProbe RuntimeBoard foreground pid=3 generation=1 host=5\n"
                   "UIKitProbe scene connected class=UIWindowScene\n"
                   "UIKitProbe scene active state=0\n"
                   "UIKitProbe window visible key=1 hidden=0\n"
                   "UIKitProbe external scene window context id=7 display=0 commit=5\n"
                   "UIKitProbe external scene host accepted context id=7\n"
                   "UIKitProbe PASS native window and red green blue red draw sequence\n")
        self.frames = [
            {"seq": n + 1, "received_s": n / 2, "width": 1170, "height": 2532,
             "color": color, "matching_samples": 25,
             "center_rgb": VERIFY["PANEL"]["COLORS"][color]}
            for n, color in enumerate(VERIFY["PATTERN"])
        ]
        self.panel = {"passed": True, "panel_on": True, "frames_received": len(self.frames),
                      "cycle": self.frames, "observations": self.frames}
        self.write_panel()
        self.write("status", "0\n")

    def write(self, name, content):
        (self.root / name).write_text(content)

    def write_panel(self):
        self.write("native-panel.json", json.dumps(self.panel))

    def inspect(self):
        return VERIFY["inspect"](self.root)

    def test_supported_evidence_passes_baseline_only(self):
        result = self.inspect()
        self.assertTrue(result["passed"], result["missing"])
        self.assertEqual(result["processes"]["UIKit IPA"], 3)
        self.assertIn("not verified", result["restart"])

    def test_host_activation_requires_the_foreground_instance(self):
        path = self.root / "scene-host.log"
        host = path.read_text().replace(
            f"RuntimeSceneHost native workspace delegate pid=3 workspace={SCENE} main=1",
            f"RuntimeSceneHost native activation requested pid=3 generation=1 scene={SCENE}.main",
        )
        path.write_text(host)
        result = self.inspect()
        self.assertTrue(result["passed"], result["missing"])
        for field, wrong in (("pid=3", "pid=11"), ("generation=1", "generation=2"),
                             (f"scene={SCENE}.main", f"scene={SCENE}.other")):
            with self.subTest(field=field):
                path.write_text(host.replace(f"requested pid=3 generation=1 scene={SCENE}.main",
                                             f"requested pid=3 generation=1 scene={SCENE}.main".replace(field, wrong)))
                self.assertTrue(any("host activation request" in issue
                                    for issue in self.inspect()["missing"]))

    def test_alternate_renderer_cannot_pass_with_matching_frames(self):
        self.write("live-activity.log", "IRSF viewer started\n")
        result = self.inspect()
        self.assertFalse(result["passed"])
        self.assertTrue(any("display bridge" in issue for issue in result["missing"]))

    def test_missing_native_owner_and_wrong_context_fail(self):
        path = self.root / "guest-processes.log"
        path.write_text(path.read_text() + "  posix_spawn /usr/libexec/runningboardd -> pid 11 (host 110, task 8)\n")
        path = self.root / "scene-host.log"
        path.write_text(path.read_text().replace("child=7", "child=19"))
        result = self.inspect()
        self.assertFalse(result["passed"])
        self.assertTrue(any("runningboardd" in issue for issue in result["missing"]))
        self.assertTrue(any("matching application CAContext" in issue for issue in result["missing"]))

    def test_stale_instance_fails(self):
        path = self.root / "UIKitProbe.log"
        path.write_text(path.read_text().replace("generation=1", "generation=2"))
        self.assertFalse(self.inspect()["passed"])

    def test_pass_flag_cannot_substitute_for_sequence(self):
        self.panel["observations"] = copy.deepcopy(self.frames)
        self.panel["observations"][2]["seq"] = 1
        self.write_panel()
        self.assertFalse(self.inspect()["passed"])
        self.panel["cycle"] = self.panel["observations"]
        self.write_panel()
        self.assertFalse(self.inspect()["passed"])

    def test_malformed_or_missing_evidence_reports_failures(self):
        (self.root / "scene-host.log").unlink()
        self.write("native-panel.json", "{broken")
        result = self.inspect()
        self.assertIn("missing or unreadable scene-host.log", result["missing"])
        self.assertIn("invalid native-panel.json", result["missing"])
        self.assertFalse(result["passed"])
