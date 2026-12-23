# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]


class CarPlayRuntimeLauncher(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
    def test_service_queues_time_events_and_preserves_errors(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / "time-events"
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation",
                            str(REPO / "tests/ikernel/carplay-time-events.m"), "-o", str(binary)],
                           check=True)
            subprocess.run([str(binary)], check=True, timeout=10, capture_output=True)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
    def test_prompt_requires_individual_live_confirmation(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / "prompt-confirmation"
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation",
                            str(REPO / "tests/ikernel/carplay-prompt-confirmation.m"),
                            "-o", str(binary)], check=True)
            result = subprocess.run([str(binary)], timeout=10, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("987654", result.stderr)

    def test_prompt_connects_only_when_carkitd_requests_setup(self):
        session = (REPO / "guest/runtime-carplay-session/main.m").read_text()
        prompt = (REPO / "guest/runtime-carplay-prompt/main.m").read_text()
        self.assertIn('NSClassFromString(@"CRSetupLauncher")', session)
        self.assertIn('"launchCarPlaySetupWithUserInfo:errorHandler:"', session)
        marker = '"/private/var/tmp/carplay-prompt-connect"'
        self.assertIn(f'open({marker},', session)
        self.assertIn(f'unlink({marker}) == 0', prompt)
        self.assertEqual(prompt.count("connectDirector();"), 1)
        self.assertLess(prompt.index(f'unlink({marker})'), prompt.index("connectDirector();"))
        self.assertIn("[activeConnection invalidate];", prompt)

    def test_carplay_launcher_is_minimal_and_registers_carkitd(self):
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            jobs = {
                "/System/Library/LaunchDaemons/com.apple.cfprefsd.plist": {
                    "Label": "com.apple.cfprefsd.xpc.daemon",
                    "Program": "/usr/sbin/cfprefsd",
                    "MachServices": {"com.apple.cfprefsd.xpc.daemon": True},
                },
                "/System/Library/LaunchDaemons/com.apple.mobilegestalt.plist": {
                    "Label": "com.apple.mobilegestalt.xpc",
                    "Program": "/usr/libexec/MobileGestaltHelper",
                    "MachServices": {"com.apple.mobilegestalt.xpc": True},
                },
                "/System/Library/LaunchDaemons/com.apple.notifyd.plist": {
                    "Label": "com.apple.notifyd",
                    "Program": "/usr/sbin/notifyd",
                    "MachServices": {"com.apple.system.notification_center": True},
                },
                "/System/Library/LaunchDaemons/com.apple.carkitd.plist": {
                    "Label": "com.apple.carkitd",
                    "Program": "/usr/libexec/carkitd",
                    "UserName": "mobile",
                    "MachServices": {"com.apple.carkit.service": True},
                },
                "/System/Library/LaunchDaemons/com.apple.accessoryd.plist": {
                    "Label": "com.apple.accessoryd",
                    "Program": "/usr/libexec/accessoryd",
                    "MachServices": {"com.apple.accessoryd.mach": True},
                },
                "/System/Library/LaunchDaemons/com.apple.backboardd.plist": {
                    "Label": "com.apple.backboardd",
                    "Program": "/usr/libexec/backboardd",
                    "MachServices": {"com.apple.backboard.services": True},
                },
            }
            jobs["com.apple.wifid"] = {"Label": "com.apple.wifid", "Program": "/usr/sbin/wifid",
                                       "MachServices": {"com.apple.wifi.manager": True}}
            jobs["com.apple.nehelper"] = {"Label": "com.apple.nehelper", "Program": "/usr/libexec/nehelper",
                                          "MachServices": {"com.apple.networkd_privileged": True}}
            for daemon in ("airplayd", "audiomxd", "rapportd", "securityd"):
                label = "com.apple." + daemon
                jobs[label] = {"Label": label, "Program": "/usr/libexec/" + daemon,
                               "MachServices": {label: True}}
            (out / "launchd.plist").write_bytes(plistlib.dumps({"LaunchDaemons": jobs}))
            result = subprocess.run([
                "python3", str(REPO / "scripts/generate-amap-launcher.py"),
                str(out), "0", "1", "0", "none", "none", "carplay",
            ], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            launcher = (out / "launch.c").read_text()
            self.assertIn("com.apple.networkd_privileged", launcher)
            self.assertIn("/usr/libexec/nehelper", launcher)
            self.assertIn("/usr/libexec/rapportd", launcher)
            self.assertIn("/usr/libexec/securityd", launcher)
            self.assertIn("XPC_SERVICE_NAME=com.apple.extensionkitservice", launcher)
            self.assertIn("/XPCServices/extensionkitservice.xpc/extensionkitservice", launcher)
            self.assertIn("/usr/local/bin/runtime-carplay", launcher)
            self.assertIn("com.apple.carkit.service", launcher)
            self.assertIn("/usr/libexec/carkitd", launcher)
            self.assertIn("com.apple.accessoryd.mach", launcher)
            self.assertIn("/usr/libexec/accessoryd", launcher)
            self.assertNotIn("RUNTIME_TRUST_ALL", launcher)
            self.assertIn("libRuntimeCarPlayPairing.dylib", launcher)
            self.assertNotIn("libRuntimeCarPlayAccessory.dylib", launcher)
            self.assertNotIn("RUNTIME_TRUST_ALL", launcher)
            self.assertNotIn("libRuntimeTrustAll", launcher)
            self.assertNotIn("runtime-iap2", launcher)
            self.assertNotIn("libRuntimeVideo.dylib", launcher)
            (out / "libRuntimeVideo.dylib").touch()
            subprocess.run(result.args, check=True)
            video = (out / "launch.c").read_text()
            self.assertIn("libRuntimeCarPlaySession.dylib:/usr/local/lib/libRuntimeVideo.dylib", video)
            self.assertIn("com.apple.cfprefsd.xpc.daemon", launcher)
            self.assertIn("com.apple.mobilegestalt.xpc", launcher)
            self.assertIn("com.apple.system.notification_center", launcher)
            self.assertNotIn("backboardd", launcher)
            self.assertNotIn("com.apple.backboard.services", launcher)
            self.assertNotIn("SpringBoard", launcher)
            self.assertNotIn("Preferences.app", launcher)
            self.assertNotIn("backboard.services", launcher)

            service = "com.apple.backboardd.virtualframebuffer"
            jobs["/System/Library/LaunchDaemons/com.apple.backboardd.plist"]["MachServices"][service] = True
            (out / "launchd.plist").write_bytes(plistlib.dumps({"LaunchDaemons": jobs}))
            subprocess.run(result.args, check=True, capture_output=True)
            launcher = (out / "launch.c").read_text()
            self.assertIn(service, launcher)
            self.assertIn("/usr/libexec/backboardd", launcher)

    def test_carplay_desktop_launcher_injects_desktop_and_registers_services(self):
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            jobs = {
                "/System/Library/LaunchDaemons/com.apple.cfprefsd.plist": {
                    "Label": "com.apple.cfprefsd.xpc.daemon",
                    "Program": "/usr/sbin/cfprefsd",
                    "MachServices": {"com.apple.cfprefsd.xpc.daemon": True},
                },
                "/System/Library/LaunchDaemons/com.apple.mobilegestalt.plist": {
                    "Label": "com.apple.mobilegestalt.xpc",
                    "Program": "/usr/libexec/MobileGestaltHelper",
                    "MachServices": {"com.apple.mobilegestalt.xpc": True},
                },
                "/System/Library/LaunchDaemons/com.apple.notifyd.plist": {
                    "Label": "com.apple.notifyd",
                    "Program": "/usr/sbin/notifyd",
                    "MachServices": {"com.apple.system.notification_center": True},
                },
                "/System/Library/LaunchDaemons/com.apple.carkitd.plist": {
                    "Label": "com.apple.carkitd",
                    "Program": "/usr/libexec/carkitd",
                    "UserName": "mobile",
                    "MachServices": {"com.apple.carkit.service": True},
                },
                "/System/Library/LaunchDaemons/com.apple.accessoryd.plist": {
                    "Label": "com.apple.accessoryd",
                    "Program": "/usr/libexec/accessoryd",
                    "MachServices": {"com.apple.accessoryd.mach": True},
                },
                "/System/Library/LaunchDaemons/com.apple.backboardd.plist": {
                    "Label": "com.apple.backboardd",
                    "Program": "/usr/libexec/backboardd",
                    "MachServices": {"com.apple.backboard.services": True},
                },
                "/System/Library/LaunchDaemons/com.apple.runningboardd.plist": {
                    "Label": "com.apple.runningboardd",
                    "Program": "/usr/libexec/runningboardd",
                    "MachServices": {"com.apple.runningboard": True},
                },
                "/System/Library/LaunchDaemons/com.apple.containermanagerd.plist": {
                    "Label": "com.apple.containermanagerd.system",
                    "Program": "/usr/libexec/containermanagerd_system",
                    "MachServices": {"com.apple.containermanagerd.system": True},
                },
                "/System/Library/LaunchDaemons/com.apple.usermanagerd.plist": {
                    "Label": "com.apple.mobile.usermanagerd",
                    "Program": "/usr/libexec/usermanagerd",
                    "MachServices": {"com.apple.mobile.usermanagerd": True},
                },
                "/System/Library/LaunchDaemons/com.apple.lsd.plist": {
                    "Label": "com.apple.lsd",
                    "Program": "/usr/libexec/lsd",
                    "MachServices": {"com.apple.lsd": True},
                },
                "/System/Library/LaunchDaemons/com.apple.CarPlayApp.plist": {
                    "Label": "com.apple.CarPlayApp",
                    "Program": "/System/Library/CoreServices/CarPlay.app/CarPlay",
                    "MachServices": {
                        "com.apple.CarPlayApp.main": True,
                        "com.apple.CarPlayApp.extra": True,
                    },
                },
            }
            jobs["/System/Library/LaunchDaemons/com.apple.configd.plist"] = {
                "Label": "com.apple.configd",
                "ProgramArguments": ["/usr/libexec/configd"],
                "MachServices": {"com.apple.SystemConfiguration.configd": True},
            }
            jobs["/System/Library/LaunchDaemons/com.apple.wifid.plist"] = {
                "Label": "com.apple.wifid",
                "Program": "/usr/sbin/wifid",
                "MachServices": {"com.apple.private.corewifi-xpc": True},
            }
            jobs["/System/Library/LaunchDaemons/com.apple.powerd.plist"] = {
                "Label": "com.apple.powerd",
                "Program": "/System/Library/CoreServices/powerd.bundle/powerd",
                "MachServices": {"com.apple.PowerManagement.control": True},
            }
            for label, name, service, executable, user in (
                ("com.apple.iconservices.iconservicesagent", "iconservicesagent", "com.apple.iconservices",
                 "/System/Library/CoreServices/iconservicesagent", "_iconservices"),
                ("com.apple.mobile.installd", "installd", "com.apple.mobile.installd",
                 "/usr/libexec/installd", "_installd"),
            ):
                jobs[label] = {"Label": label, "Program": executable, "UserName": user,
                               "MachServices": {service: True}}
                (out / name).touch()
            (out / "launchd.plist").write_bytes(plistlib.dumps({"LaunchDaemons": jobs}))
            app = {
                "bundle_id": "com.apple.CarPlayApp",
                "app": "/Applications/CarPlay.app/CarPlay",
                "env": {"HOME": "/private/var/mobile"},
                "scene_domains_merged": True,
            }
            info = out / "bundle/Applications/CarPlay.app/Info.plist"
            info.parent.mkdir(parents=True)
            info.write_bytes(plistlib.dumps({"BSServiceDomains": {
                "OriginalDomain": {"Services": {"com.apple.frontboard.system-service": {}}}
            }}))
            import json
            (out / "launch.json").write_text(json.dumps(app))
            result = subprocess.run([
                "python3", str(REPO / "scripts/generate-amap-launcher.py"),
                str(out), "0", "1", "0", "app", "--default-shell", "carplay-desktop",
            ], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            launcher = (out / "launch.c").read_text()
            self.assertNotIn("BSServiceDomains=", launcher)
            self.assertRegex(launcher, r'"--provider-no-args",\s*"com\.apple\.PowerManagement\.control",\s*'
                                       r'"/System/Library/CoreServices/powerd\.bundle/powerd"')
            self.assertIn("com.apple.private.corewifi-xpc", launcher)
            self.assertRegex(launcher, r'"--autostart-provider",\s*"com\.apple\.SystemConfiguration\.configd",\s*'
                                       r'"/usr/libexec/configd",\s*"--provider-arg",\s*"-d"')
            self.assertRegex(launcher, r'"--autostart-provider",\s*"com\.apple\.wifi\.manager",\s*"/usr/sbin/wifid"')
            self.assertIn("/usr/local/lib/libRuntimeCarPlayDesktop.dylib", launcher)
            self.assertIn("DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib:/usr/local/lib/libRuntimeCarPlayDesktop.dylib", launcher)
            subprocess.run(result.args, check=True, env=dict(os.environ, IOSRUNTIME_WIRELESS_DISPLAY="1"))
            wireless = (out / "launch.c").read_text()
            self.assertNotIn("libRuntimeCarPlayDesktop.dylib", wireless)
            self.assertIn("libRuntimeLocation.dylib", wireless)
            self.assertEqual(wireless, launcher.replace(":/usr/local/lib/libRuntimeCarPlayDesktop.dylib", ""))
            self.assertIn("XPC_SERVICE_NAME=com.apple.CarPlayApp", launcher)
            self.assertIn("__CFBundleIdentifier=com.apple.CarPlayApp", launcher)
            self.assertIn("com.apple.CarPlayApp.main", launcher)
            self.assertIn("com.apple.CarPlayApp.extra", launcher)
            self.assertIn("com.apple.carkit.service", launcher)
            self.assertIn("/usr/libexec/carkitd", launcher)
            self.assertIn("com.apple.accessoryd.mach", launcher)
            self.assertIn("/usr/libexec/accessoryd", launcher)
            self.assertNotIn("runtime-iap2", launcher)
            self.assertIn("/System/Library/CoreServices/iconservicesagent", launcher)
            self.assertIn("com.apple.mobile.installd", launcher)
            self.assertIn("/usr/libexec/installd", launcher)
            self.assertIn("com.apple.runningboard", launcher)
            self.assertIn("/usr/local/bin/runtime-board-xpc", launcher)
            self.assertIn("com.apple.backboard.services", launcher)
            self.assertIn("/usr/libexec/backboardd", launcher)
            self.assertNotIn("SpringBoard", launcher)
            self.assertNotIn("Preferences.app", launcher)
            self.assertNotIn("AMap", launcher)
            self.assertNotIn("amap", launcher.lower())

            bundle = "/private/var/containers/Bundle/Application/TEST/Example.app"
            (out / "bundle" / bundle.lstrip("/")).mkdir(parents=True)
            extra = {"bundle_id": "org.example.app", "app": bundle + "/Example",
                     "env": {"HOME": "/private/var/mobile/Containers/Data/Application/TEST"}}
            (out / "extra-launch-0.json").write_text(json.dumps(extra))
            declared = {"com.apple.developer.example": True, "com.apple.private.example": True}
            (out / "declared.plist").write_bytes(plistlib.dumps(declared))
            tool = out / "codesign"
            tool.write_text('#!/bin/sh\n[ "$1" = "-d" ] && cat "$(dirname "$0")/declared.plist"\n')
            tool.chmod(0o755)
            subprocess.run(result.args, check=True, env=dict(os.environ,
                PATH=str(out) + os.pathsep + os.environ["PATH"], IOSRUNTIME_WIRELESS_DISPLAY="1"))
            record, = plistlib.loads((out / "applications.plist").read_bytes())
            self.assertEqual(record["Path"], bundle)
            self.assertEqual(record["Entitlements"], {"com.apple.developer.example": True})
            launcher = (out / "launch.c").read_text()
            self.assertNotIn("libRuntimeCarPlayApp", launcher)
            self.assertNotIn("BSServiceDomains=", launcher)

    def test_desktop_script_uses_1280x720_panel_without_heartbeat_override(self):
        script = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        self.assertIn("--panel 1280x720 --panel-scale 2", script)
        self.assertNotIn("--panel 1280x720 --refresh 60", script)
        carplay = REPO / "scripts/run-carplay-desktop.sh"
        self.assertTrue(carplay.stat().st_mode & 0o111)
        result = subprocess.run([str(carplay), "--unknown"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Usage:", result.stderr)

    def test_carplay_desktop_render_contract(self):
        desktop = (REPO / "guest/runtime-carplay-desktop/main.m").read_text()
        scene = (REPO / "guest/runtime-scene-host/main.m").read_text()
        harness = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        self.assertIn('WallpaperHero', desktop)
        self.assertIn('%@-%@.jpg', desktop)
        self.assertIn('rootView.layer.contents', desktop)
        self.assertIn('desktop.sidebar.installed', desktop)
        self.assertIn('runtime-carplay-desktop.ready', desktop)
        self.assertIn('runtime-carplay-desktop.ready', scene)
        self.assertIn('CRMapTileView', desktop)
        self.assertIn('is.autonavi.com', desktop)
        self.assertIn('open-meteo.com', desktop)
        self.assertIn('nominatim.openstreetmap.org', desktop)
        self.assertIn('DBTodayViewController', desktop)
        self.assertIn('DBNavigationMapWidgetViewController', desktop)
        self.assertIn('widget.geocode.city', desktop)
        self.assertNotIn('RUNTIME_CARPLAY_WIDGET_PROBE', desktop)
        self.assertIn('--panel 1280x720 --panel-scale 2', harness)
        self.assertIn('cleanup_root', harness)
        self.assertNotIn('RUNTIME_CARPLAY_HOME_ONLY', desktop)
        self.assertNotIn('RUNTIME_CARPLAY_PLAIN', desktop)

    def test_app_scene_touch_and_recent_contract(self):
        desktop = (REPO / "guest/runtime-carplay-desktop/main.m").read_text()
        scene = (REPO / "guest/runtime-scene-host/main.m").read_text()
        touch = (REPO / "guest/runtime-carplay-touch/main.m").read_text()
        harness = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        generator = (REPO / "scripts/generate-amap-launcher.py").read_text()
        self.assertIn('runtime-panel-touch', desktop)
        self.assertIn('launch-app', desktop)
        self.assertIn('activate-app', desktop)
        self.assertIn('runtime-recent-apps', desktop)
        self.assertIn('sidebar.recent.reloaded', desktop)
        self.assertIn('insideHomeTarget', desktop)
        self.assertIn('runtime-foreground-bundle', scene)
        self.assertIn('recordRecentApplication', scene)
        self.assertIn('recent-apps updated', scene)
        self.assertIn('launch-app reused existing', scene)
        self.assertIn('CAShapeLayer', scene)
        self.assertIn('CGPathCreateWithRect(CGRectMake(0, 0, 64', scene)
        self.assertIn('runtime-carplay-touch/build.sh', harness)
        self.assertIn('libRuntimeTouch.dylib', harness)
        self.assertIn('libRuntimeTouch.dylib', generator)
        self.assertIn('UITouchPhaseBegan', touch)
        self.assertIn('UITouchPhaseEnded', touch)

    def test_carplay_app_scene_bridge_and_gpu_allowlist_contract(self):
        app = (REPO / "guest/runtime-carplay-app/main.m").read_text()
        templates = (REPO / "guest/runtime-carplay-app/vehicle-templates.m").read_text()
        harness = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        generator = (REPO / "scripts/generate-amap-launcher.py").read_text()
        self.assertIn("runtime-carplay-app/build.sh", harness)
        self.assertIn("libRuntimeCarPlayApp.dylib", harness)
        self.assertIn("libRuntimeCarPlayApp.dylib", generator)
        self.assertIn("extra-launch-*.json", harness)
        self.assertIn("--gpu-only '$alt_executable'", harness)
        self.assertIn("CPTemplateApplicationScene", app)
        self.assertIn("CPInterfaceController", app)
        self.assertIn("CPTemplateProviding", templates)
        self.assertIn("setRootTemplate:", templates)
        self.assertIn("setRootTemplate:animated:reply:", app)
        self.assertIn("pushTemplate:animated:completion:", app)
        self.assertIn("pushSearchTemplate:withProxyDelegate:animated:presentationStyle:reply:", app)
        self.assertIn("pushListTemplate:withProxyDelegate:animated:presentationStyle:reply:", app)
        self.assertIn("updateSections:", app)
        self.assertIn("iosruntime_templates_refresh", app)
        self.assertIn("pushSearchTemplate:withProxyDelegate:animated:presentationStyle:reply:", templates)
        self.assertIn("pushListTemplate:withProxyDelegate:animated:presentationStyle:reply:", templates)
        self.assertIn("iosruntime_templates_refresh", templates)
        self.assertIn("iosruntime_connect_templates", app)

    def test_carplay_touch_targets_cpwindow_for_template_actions(self):
        touch = (REPO / "guest/runtime-carplay-touch/main.m").read_text()
        app = (REPO / "guest/runtime-carplay-app/main.m").read_text()
        self.assertIn("RuntimeCarPlayCurrentWindow", app)
        self.assertIn('dlsym(RTLD_DEFAULT, "RuntimeCarPlayCurrentWindow")', touch)
        self.assertIn('@"CPWindow"', touch)
        self.assertIn("_touchesEventForWindow:window", touch)

    def test_audio_link_and_host_capability_contract(self):
        panel = (REPO / "app/src/debug/java/dev/iosruntime/ikernel/NativePanelActivity.java").read_text()
        harness = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        probe = (REPO / "guest/runtime-carplay/main.m").read_text()
        gradle = (REPO / "app/build.gradle").read_text()
        self.assertIn('AudioTrack', panel)
        self.assertIn('0x55414449', panel)
        self.assertIn('Audio link connected on port', panel)
        self.assertIn('panelPort + 1', panel)
        self.assertIn('runtime-host-capabilities', harness)
        self.assertIn('bluetooth_enabled', harness)
        self.assertIn('wifi_rssi', harness)
        self.assertIn('host.capabilities', probe)
        self.assertIn('runtime-host-capabilities', probe)
        self.assertIn('wifi_available=', probe)
        self.assertIn('bluetooth_available=', probe)
        self.assertIn('buildRuntimeTouch', gradle)
        self.assertIn('libRuntimeTouch.dylib', gradle)

    def test_carplay_dashboard_and_instrument_cluster_contract(self):
        app = (REPO / "guest/runtime-carplay-app/main.m").read_text()
        scene = (REPO / "guest/runtime-scene-host/main.m").read_text()
        desktop = (REPO / "guest/runtime-carplay-desktop/main.m").read_text()
        self.assertIn("CPTemplateApplicationDashboardSceneSessionRoleApplication", app)
        self.assertIn("CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication", app)
        self.assertIn("AMapCarPlayDashboardSceneDelegate", app)
        self.assertIn("AMapCarPlayInstrumentClusterSceneDelegate", app)
        self.assertIn("CPDashboardController", app)
        self.assertIn("CPInstrumentClusterController", app)
        self.assertIn("templateApplicationDashboardScene:didConnectDashboardController:toWindow:", app)
        self.assertIn("templateApplicationInstrumentClusterScene:didConnectInstrumentClusterController:", app)
        self.assertIn("carplay.%@.delegate.call", app)
        self.assertIn("CPUITemplateDashboardSceneSpecification", scene)
        self.assertIn("CPUITemplateInstrumentClusterSceneSpecification", scene)
        self.assertIn("runtime-show-cluster", scene)
        self.assertIn("runtime-show-dashboard", scene)
        self.assertIn("aux attach kind=", scene)
        self.assertIn("CPSupportsDashboardNavigationScene", desktop)
        self.assertIn("CPSupportsInstrumentClusterNavigationScene", desktop)
        self.assertNotIn("RuntimeDumpClusterClassesOnce", app)

    def test_carplay_lane_guidance_contract(self):
        nav = (REPO / "guest/runtime-carplay-app/vehicle-navigation.m").read_text()
        self.assertIn("setCurrentLaneGuidance:", nav)
        self.assertIn("updateLaneGuidance:", nav)
        self.assertIn("updateLaneGuidances:", nav)
        self.assertIn("addLaneGuidances:", nav)
        self.assertIn("clearCurrentLaneGuidance", nav)
        self.assertIn("laneObjectsForGuidance:", nav)
        self.assertIn("laneArrowForAngles:", nav)
        self.assertIn("laneRowForGuidance:", nav)
        self.assertIn("laneRowForGuidance:(id)guidance frame:", nav)
        self.assertIn("IOSVehicleLaneGuidance", nav)
        self.assertIn("laneGuidance", nav)

    def _runtime_trace_scope(self, mode):
        script = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        start = script.index("scope=runtime-trustd")
        end = script.index("panel_port=0", start)
        snippet = script[start:end]
        result = subprocess.run([
            "bash", "-c",
            "set -euo pipefail\n"
            "app_ipa=; trace_system_container=0; scene_host_mode=none; "
            "output=/tmp; logging=trap,missing,load\n"
            f"mode={mode}\n" + snippet + "\nprintf '%s\\n' \"$scope\"",
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip().split(",")

    def test_carplay_modes_trace_audio_and_power_services(self):
        for mode in ("carplay", "carplay_desktop"):
            scope = self._runtime_trace_scope(mode)
            self.assertIn("airplayd", scope, mode)
            self.assertIn("audiomxd", scope, mode)
            self.assertIn("powerd", scope, mode)
        scope = self._runtime_trace_scope("amap")
        self.assertIn("backboardd", scope)
        self.assertNotIn("audiomxd", scope)
        self.assertNotIn("powerd", scope)

    def test_unknown_mode_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            result = subprocess.run([
                "python3", str(REPO / "scripts/generate-amap-launcher.py"),
                str(out), "0", "0", "0", "none", "none", "other",
            ], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unknown runtime mode", result.stderr)

    def test_entry_scripts_are_executable_and_document_usage(self):
        script = REPO / "scripts/run-carplay.sh"
        self.assertTrue(script.stat().st_mode & 0o111)
        result = subprocess.run([str(REPO / "scripts/run-carplay.sh"), "--unknown"],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Usage:", result.stderr)


    def test_host_trust_handles_apple_accessory_policy_and_marker_extension(self):
        trust = (REPO / "app/src/main/java/dev/iosruntime/ikernel/ServerTrust.java").read_text()
        self.assertIn("1.2.840.113635.100.6.36", trust)
        self.assertIn("addCertPathChecker(new AppleAccessoryExtensionChecker())", trust)
        trustd = (REPO / "guest/runtime-trustd/main.m").read_text()
        self.assertIn("1.2.840.113635.100.1.52", trustd)
        self.assertNotIn("rejected-request", trustd)
        self.assertNotIn("RUNTIME_TRUST_ALL", trustd)

    def test_pack_app_adds_carplay_location_usage_descriptions(self):
        import plistlib
        import zipfile
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / "CarPlay.app"
            app.mkdir()
            (app / "CarPlay").write_bytes(b"\x7fELF")
            (app / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "com.apple.CarPlayApp",
                "CFBundleExecutable": "CarPlay",
            }))
            out = root / "carplay.ipa"
            result = subprocess.run(["python3", str(REPO / "tools/ikernel/pack-app.py"), str(app), str(out)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            with zipfile.ZipFile(out) as archive:
                plist = plistlib.loads(archive.read("Payload/CarPlay.app/Info.plist"))
            self.assertEqual(plist["NSLocationWhenInUseUsageDescription"],
                             "CarPlay uses location for the map and weather widgets.")
            self.assertEqual(plist["NSLocationAlwaysAndWhenInUseUsageDescription"],
                             "CarPlay uses location for the map and weather widgets.")


    DESKTOP_READY_LOG = (
        "  getattrlist /private/var/tmp/runtime-carplay-desktop.ready common 0x8 vol 0 dir 0 file 0 fork 0 opts 0x1 size 12\n"
        "  write fd 2: [CarPlayDesktop][main] desktop.ready.\n"
        "  write fd 7: RuntimeSceneHost desktop ready file=1 attempt=8.\n"
        "  write fd 7: RuntimeSceneHost native attach pid=3 child=1 child-commit=0 parent=2 parent-commit=1 acknowledged=1 rendered=1.\n"
        "  write fd 2: [CarPlayDesktop][main] home.loaded view=yes frame=640x360.\n"
        "  write fd 2: [CarPlayDesktop][main] desktop.attached.\n"
        "  SwapEnd state: 0:1 8:2\n"
    )

    def _run_desktop_verdict(self, guest_log, status, panel_status=0, wireless=False):
        script = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        begin = "# carplay-desktop-verdict:begin"
        end = "# carplay-desktop-verdict:end"
        self.assertIn(begin, script)
        self.assertIn(end, script)
        function = script[script.index(begin):script.index(end) + len(end)]
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            (out / "guest.log").write_text(guest_log)
            runner = out / "verdict.sh"
            runner.write_text(
                "set -euo pipefail\n" + function + "\n"
                'carplay_desktop_verdict "$1" "$2" "$3"\n'
            )
            return subprocess.run(
                ["bash", str(runner), str(out), str(status), str(panel_status)],
                env=dict(os.environ, IOSRUNTIME_WIRELESS_DISPLAY="1" if wireless else "0"),
                capture_output=True, text=True)

    def test_guest_user_defaults(self):
        prefs = REPO / "guest/runtime-render"
        for domain, key in (("springboard", "SBDontLockEver"),
                            ("purplebuddy", "SetupDone"),
                            ("purplebuddy", "ForceNoBuddy"),
                            ("assistant.support", "Assistant Enabled")):
            values = plistlib.loads((prefs / f"com.apple.{domain}.plist").read_bytes())
            self.assertIs(values[key], True)

    def test_wireless_requires_virtual_framebuffer_request(self):
        result = self._run_desktop_verdict(self.DESKTOP_READY_LOG, 124, wireless=True)
        self.assertIn("missing virtual framebuffer request", result.stderr)
        request = "com.apple.backboardd.virtualframebuffer|lookup-handle=0"
        result = self._run_desktop_verdict(request, 124, wireless=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Confirm received frames", result.stdout)

    def test_carplay_desktop_verdict_accepts_timeout_with_desktop_evidence(self):
        result = self._run_desktop_verdict(self.DESKTOP_READY_LOG, 124)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("CarPlay desktop guest status=124", result.stdout)

    def test_carplay_desktop_verdict_accepts_normal_exit_with_evidence(self):
        result = self._run_desktop_verdict(self.DESKTOP_READY_LOG, 0)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_carplay_desktop_verdict_requires_ready_log_not_path_query(self):
        log = (
            "  getattrlist /private/var/tmp/runtime-carplay-desktop.ready common 0x8 vol 0 dir 0 file 0 fork 0 opts 0x1 size 12\n"
            "  write fd 7: RuntimeSceneHost desktop ready file=1 attempt=120.\n"
            "  SwapEnd state: 0:1 8:2\n"
        )
        result = self._run_desktop_verdict(log, 124)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing desktop.ready evidence", result.stderr)

    def test_carplay_desktop_verdict_passes_through_abnormal_guest_status(self):
        result = self._run_desktop_verdict(self.DESKTOP_READY_LOG, 133)
        self.assertEqual(result.returncode, 133)
        self.assertIn("CarPlay desktop guest status=133", result.stdout)

    def test_carplay_desktop_verdict_fails_when_panel_validator_fails(self):
        result = self._run_desktop_verdict(self.DESKTOP_READY_LOG, 124, panel_status=7)
        self.assertEqual(result.returncode, 7)
        self.assertIn("panel validator failed status=7", result.stderr)

    def test_carplay_desktop_verdict_rejects_main_process_crash(self):
        crash = self.DESKTOP_READY_LOG + (
            "ikernel: guest breakpoint (brk) (/private/var/containers/Bundle/Application/X/CarPlay.app/CarPlay pid 3): "
            "signal 5 code 1 pc 0x1 lr 0x1 sp 0x1 fault 0x1\n"
            "ikernel: guest process ends on signal 5\n"
            "ikernel: pid 3 (/private/var/containers/Bundle/Application/X/CarPlay.app/CarPlay) exits, status 0x5\n"
        )
        result = self._run_desktop_verdict(crash, 124)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("main process crashed", result.stderr)

    def test_carplay_desktop_verdict_rejects_raw_exception(self):
        log = self.DESKTOP_READY_LOG + (
            "  write fd 2: [CarPlayDesktop] raw.exception\n"
            "  write fd 2: [CarPlayDesktop][main] dashboard.launch.exception.name=NSInvalidArgumentException.\n"
        )
        result = self._run_desktop_verdict(log, 124)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("main process crashed", result.stderr)

    def test_carplay_desktop_verdict_rejects_abnormal_main_exit_even_with_ready(self):
        log = self.DESKTOP_READY_LOG + (
            "ikernel: pid 3 (/private/var/containers/Bundle/Application/X/CarPlay.app/CarPlay) exits, status 0x5\n"
        )
        result = self._run_desktop_verdict(log, 124)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("main process exited abnormally", result.stderr)

    def test_carplay_desktop_verdict_requires_native_attach_render_evidence(self):
        log = self.DESKTOP_READY_LOG.replace(
            "  write fd 7: RuntimeSceneHost native attach pid=3 child=1 child-commit=0 parent=2 "
            "parent-commit=1 acknowledged=1 rendered=1.\n", "")
        result = self._run_desktop_verdict(log, 124)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("native attach rendered evidence", result.stderr)


if __name__ == "__main__":
    unittest.main()
