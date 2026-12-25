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
    def test_setup_forwarding_and_native_fallback(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / "setup-forwarding"
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation",
                            str(REPO / "tests/ikernel/carplay-setup-forwarding.m"),
                            str(REPO / "guest/runtime-services/carplay-prompt/prompt-protocol.c"),
                            str(REPO / "guest/ipc/unix.c"), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=10, capture_output=True)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS VideoToolbox")
    def test_video_plugin_registration_and_nv12(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'video-plugin'
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-Wall', '-Werror',
                            '-framework', 'Foundation', '-framework', 'CoreMedia',
                            '-framework', 'CoreVideo', '-framework', 'VideoToolbox',
                            REPO / 'tests/ikernel/video-plugin.m', '-o', binary], check=True)
            subprocess.run([binary], check=True)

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
            ipc_object = Path(temporary) / "ipc.o"
            ipc_archive = Path(temporary) / "libruntime_ipc.a"
            subprocess.run(["cc", "-std=c11", "-c", str(REPO / "guest/ipc/unix.c"),
                            "-o", str(ipc_object)], check=True)
            subprocess.run(["ar", "rcs", str(ipc_archive), str(ipc_object)], check=True)
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation",
                            str(REPO / "tests/ikernel/carplay-prompt-confirmation.m"),
                            str(REPO / "guest/runtime-services/carplay-prompt/sharing.m"),
                            str(REPO / "guest/runtime-services/carplay-prompt/remote-alert.m"),
                            str(REPO / "guest/runtime-services/carplay-prompt/prompt-protocol.c"), str(ipc_archive),
                            "-o", str(binary)], check=True)
            result = subprocess.run([str(binary)], timeout=10, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("987654", result.stderr)

    def test_prompt_connects_only_when_carkitd_requests_setup(self):
        session = (REPO / "guest/runtime-carplay-session/main.m").read_text()
        prompt = (REPO / "guest/runtime-services/carplay-prompt/main.m").read_text()
        self.assertIn('NSClassFromString(@"CRSetupLauncher")', session)
        self.assertIn('"launchCarPlaySetupWithUserInfo:errorHandler:"', session)
        self.assertIn('runtime_connect_unix("/private/var/tmp/carplay-prompt.sock")', session)
        self.assertIn('.command = CP_PROMPT_CONNECT', session)
        self.assertIn('message.command == CP_PROMPT_CONNECT', prompt)
        self.assertNotIn('carplay-prompt-connect', session + prompt)
        self.assertNotIn('pollRequests', prompt)
        self.assertNotIn('@".choice"', prompt)
        self.assertIn("[activeConnection invalidate];", prompt)

    def inspect_official_firmware(self):
        if sys.platform != "darwin":
            self.skipTest("需要 macOS CoreFoundation")
        import test_runtime_firmware as firmware_tests
        providers = plistlib.loads((REPO / 'guest/runtime-manager/providers.plist').read_bytes())
        special = {
            'com.apple.configd': ('/usr/libexec/configd', 'com.apple.SystemConfiguration.configd'),
            'com.apple.wifid': ('/usr/sbin/wifid', 'com.apple.private.corewifi-xpc'),
            'com.apple.carkitd': ('/usr/libexec/carkitd', 'com.apple.carkit.service'),
            'com.apple.accessoryd': ('/usr/libexec/accessoryd', 'com.apple.accessoryd.mach'),
            'com.apple.powerd': ('/System/Library/CoreServices/powerd.bundle/powerd', 'com.apple.PowerManagement.control'),
        }
        jobs = []
        for label in providers['FirmwareJobs']:
            program, name = special.get(label, ('/usr/libexec/' + label, label))
            job = {'Label': label, 'ProgramArguments': [program],
                   'MachServices': {name: {'ResetAtClose': True}}}
            if label == 'com.apple.mobile.installd': job['UserName'] = '_installd'
            if label == 'com.apple.iconservices.iconservicesagent': job['UserName'] = '_iconservices'
            jobs.append(job)
        inspector_type = firmware_tests.RuntimeFirmwareTest
        inspector_type.setUpClass()
        try:
            return inspector_type('test_firmware_fields_and_provider_grouping').inspect(jobs, providers)
        finally:
            inspector_type.tearDownClass()

    def test_carplay_services_are_read_from_the_official_firmware_catalog(self):
        lines, raw = self.inspect_official_firmware()
        self.assertIn(['NAME', 'com.apple.carkitd', 'com.apple.carkit.service', '1'], lines)
        self.assertIn(['NAME', 'com.apple.accessoryd', 'com.apple.accessoryd.mach', '1'], lines)
        self.assertIn(['ARG', 'com.apple.nehelper', '/usr/libexec/com.apple.nehelper'], lines)
        self.assertIn(['ARG', 'com.apple.configd', '-d'], lines)
        for label in ('com.apple.carkitd', 'com.apple.wifid', 'com.apple.airplayd',
                      'com.apple.coreaccessories.ACCCarPlayService'):
            self.assertNotIn('DYLD_INSERT_LIBRARIES', raw[label].get('EnvironmentVariables', {}))
        self.assertEqual(raw['com.apple.extensionkitservice']['EnvironmentVariables']['XPC_SERVICE_NAME'], 'com.apple.extensionkitservice')
        self.assertNotIn('RUNTIME_TRUST_ALL', str(raw))

    def test_desktop_uses_the_same_services_and_native_provider_identities(self):
        lines, raw = self.inspect_official_firmware()
        jobs = {line[1]: line for line in lines if line[0] == 'JOB'}
        self.assertEqual(jobs['com.apple.mobile.installd'][4:7], ['1000', '33', '33'])
        self.assertEqual(jobs['com.apple.iconservices.iconservicesagent'][4:7], ['1000', '276', '276'])
        self.assertEqual(raw['com.apple.iconservices.iconservicesagent']['EnvironmentVariables']['HOME'], '/private/var/db/iconservices')
        self.assertIn(['NAME', 'com.apple.wifid', 'com.apple.wifi.manager', '0'], lines)
        self.assertTrue(raw['com.apple.CarPlayApp']['RuntimeRegisterOnly'])
        harness = (REPO / 'guest/runtime-render/test-backboard.sh').read_text()
        self.assertIn('/Applications/CarPlay.app/CarPlay', harness)
        self.assertIn('probe_arguments+=" /usr/local/lib/libRuntimeCarPlayDesktop.dylib"', harness)
        self.assertNotIn('generate-runtime-launcher', harness)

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
        self.assertNotIn('runtime-carplay-desktop.ready', desktop)
        self.assertNotIn('runtime-carplay-desktop.ready', scene)
        self.assertIn('sceneLayerManagerDidUpdateLayers:', scene)
        self.assertIn('slot == host.pendingCarPlay', scene)
        self.assertIn('CRMapTileView', desktop)
        self.assertIn('dev.iosruntime.carplay-map.plist', desktop)
        self.assertIn('source[@"TileURLTemplate"]', desktop)
        self.assertIn('source[@"Attribution"]', desktop)
        self.assertNotIn('is.autonavi.com', desktop)
        self.assertNotIn('com.autonavi.amap', desktop)
        self.assertIn('IOSInstalledApplications()', desktop)
        self.assertIn('IOSAppSupportsCarPlay(installed[identifier])', desktop)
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
        self.assertIn('runtimePanelStart(', desktop)
        self.assertNotIn('runtime-panel-touch', desktop)
        self.assertNotIn('runtime-panel-touch', touch)
        self.assertNotIn('runtime-foreground-bundle', desktop)
        self.assertNotIn('runtime-foreground-bundle', touch)
        self.assertIn('launch-app', desktop)
        self.assertIn('activate-app', desktop)
        self.assertIn('runtime-recent-apps', desktop)
        self.assertIn('sidebar.recent.reloaded', desktop)
        self.assertIn('insideHomeTarget', desktop)
        self.assertIn('publishForeground(bundle)', scene)
        self.assertIn('recordRecentApplication', scene)
        self.assertIn('recent-apps updated', scene)
        operation = scene[scene.index('static void performApplicationOperation'):scene.index('static void handleMessage', scene.index('static void performApplicationOperation'))]
        self.assertIn('rb_call(RB_CAN_LAUNCH', operation)
        self.assertIn('rb_call(RB_QUERY', operation)
        self.assertIn('resolveLaunchedApp(host, bundle, 0, completion)', operation)
        self.assertLess(operation.index('workspaceForBundle(host, bundle)'), operation.index('RB_LAUNCH_APP'))
        resolution = scene[scene.index('static void resolveLaunchedApp(RuntimeSceneHost *host, NSString *bundle, int attempt, void (^completion)(int)) {'):scene.index('static void activateForegroundScene(RuntimeSceneHost *host, pid_t pid, NSString *identifier) {')]
        self.assertIn('snprintf(alt.bundle', resolution)
        self.assertIn('rb_call(RB_QUERY, &alt', resolution)
        self.assertNotIn('RB_QUERY_ALT', scene)
        self.assertLess(resolution.index('rb_call(RB_ACQUIRE'), resolution.index('host.owner = alt.pid'))
        self.assertIn('if (acquire)', resolution)
        self.assertIn('activateForegroundSceneWithCompletion', resolution)
        self.assertIn('if (completion) completion(0)', scene)
        control = (REPO / 'guest/runtime-scene-host/control.m').read_text()
        self.assertIn('startSceneControl(', scene)
        self.assertIn('rb_call(RB_WATCH_APPS', control)
        self.assertIn('rb_call(RB_NEXT_APP', control)
        self.assertIn('sendFrame(RC_CONTROL_RESULT, request', control)
        self.assertIn('sendFrame(RC_CONTROL_SNAPSHOT', control)
        self.assertIn('if (peer && reply)', scene)
        self.assertIn('gExternalDisplayConnected = connected', scene)
        self.assertIn('rb_call(RB_DEVICE, &record', scene)
        self.assertIn('startCarPlayDesktop(host, ^(int result)', scene)
        self.assertIn('--system-env IOSRUNTIME_EXTERNAL_DISPLAY=1', harness)
        self.assertIn('CAShapeLayer', scene)
        self.assertIn('CGPathCreateWithRect(CGRectMake(0, 0, 64', scene)
        self.assertIn(':app:buildRuntimeTouch', harness)
        self.assertIn('libRuntimeTouch.dylib', harness)
        manager = (REPO / 'guest/runtime-manager/main.c').read_text()
        self.assertIn('libRuntimeTouch.dylib', manager)
        self.assertIn('UITouchPhaseBegan', touch)
        self.assertIn('UITouchPhaseEnded', touch)

    def test_carplay_app_scene_bridge_and_gpu_allowlist_contract(self):
        app = (REPO / "guest/runtime-carplay-app/main.m").read_text()
        templates = (REPO / "guest/runtime-carplay-app/vehicle-templates.m").read_text()
        harness = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        self.assertIn(":app:buildRuntimeCarPlayApp", harness)
        self.assertIn("libRuntimeCarPlayApp.dylib", harness)
        manager = (REPO / "guest/runtime-manager/main.c").read_text()
        self.assertIn("libRuntimeCarPlayApp.dylib", manager)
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
        panel = (REPO / "app/src/main/java/dev/iosruntime/ikernel/NativePanelActivity.java").read_text()
        harness = (REPO / "guest/runtime-render/test-backboard.sh").read_text()
        probe = (REPO / "guest/runtime-carplay/main.m").read_text()
        gradle = (REPO / "app/build.gradle").read_text()
        audio = (REPO / "app/src/main/java/dev/iosruntime/ikernel/AudioLink.java").read_text()
        self.assertIn('AudioTrack', audio)
        self.assertIn('HostLinkProtocol.readAudioHeader', audio)
        self.assertIn('devices.start(new AudioLink(endpoints.path("audio")))', panel)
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
        self.assertIn('RuntimeCarPlaySceneDeclaration(', app)
        self.assertIn('declaration[@"UISceneDelegateClassName"]', app)
        self.assertIn('original.delegateClass || original.storyboard', app)
        self.assertIn('gOriginalConfigurationIMP)(self, command, application, session, options)', app)
        self.assertNotIn('AMapCarPlay', app)
        self.assertNotIn('strstr(name, "CarPlaySceneDelegate")', app)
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

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
    def test_scene_declarations_support_independent_application_delegates(self):
        source = (REPO / 'guest/runtime-carplay-app/main.m').read_text()
        start = source.index('static NSDictionary *RuntimeCarPlaySceneDeclaration(')
        helper = source[start:source.index('\n}', start) + 2]
        harness = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
int main(void) {
    @autoreleasepool {
        NSString *application = @"CPTemplateApplicationSceneSessionRoleApplication";
        NSString *dashboard = @"CPTemplateApplicationDashboardSceneSessionRoleApplication";
        NSString *cluster = @"CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication";
        NSDictionary *navigation = @{@"UIApplicationSceneManifest": @{@"UISceneConfigurations": @{
            application: @[@{@"UISceneConfigurationName": @"standard", @"UISceneDelegateClassName": @"VectorNavigationDelegate"},
                           @{@"UISceneConfigurationName": @"secondary", @"UISceneDelegateClassName": @"SecondaryNavigationDelegate"}],
            dashboard: @[@{@"UISceneDelegateClassName": @"VectorDashboardDelegate"}],
            cluster: @[@{@"UISceneDelegateClassName": @"VectorClusterDelegate"}]
        }}};
        NSDictionary *delivery = @{@"UIApplicationSceneManifest": @{@"UISceneConfigurations": @{
            application: @[@{@"UISceneConfigurationName": @"delivery", @"UISceneDelegateClassName": @"DeliveryWindowCoordinator"}]
        }}};
        assert([RuntimeCarPlaySceneDeclaration(navigation, application, nil)[@"UISceneDelegateClassName"] isEqual:@"VectorNavigationDelegate"]);
        assert([RuntimeCarPlaySceneDeclaration(navigation, application, @"secondary")[@"UISceneDelegateClassName"] isEqual:@"SecondaryNavigationDelegate"]);
        assert([RuntimeCarPlaySceneDeclaration(navigation, dashboard, nil)[@"UISceneDelegateClassName"] isEqual:@"VectorDashboardDelegate"]);
        assert([RuntimeCarPlaySceneDeclaration(navigation, cluster, nil)[@"UISceneDelegateClassName"] isEqual:@"VectorClusterDelegate"]);
        assert([RuntimeCarPlaySceneDeclaration(delivery, application, @"delivery")[@"UISceneDelegateClassName"] isEqual:@"DeliveryWindowCoordinator"]);
        assert(RuntimeCarPlaySceneDeclaration(delivery, dashboard, nil) == nil);
        assert(RuntimeCarPlaySceneDeclaration(@{}, application, nil) == nil);
    }
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            (path / 'declarations.m').write_text('#import <Foundation/Foundation.h>\n' + helper + harness)
            subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation',
                            path / 'declarations.m', '-o', path / 'declarations'], check=True)
            subprocess.run([path / 'declarations'], check=True)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
    def test_carplay_catalog_reads_installed_bundle_metadata(self):
        source = (REPO / 'guest/runtime-carplay-desktop/main.m').read_text()
        helpers = []
        for signature in ('static NSDictionary<NSString *, NSDictionary *> *IOSApplicationsInDirectories(',
                          'static BOOL IOSAppSupportsCarPlay('):
            start = source.index(signature)
            helpers.append(source[start:source.index('\n}', start) + 2])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            system, installed = path / 'system', path / 'installed'
            for relative, identifier, carplay in (
                    ('system/Utility.app', 'org.example.utility', False),
                    ('installed/UUID1/Vector.app', 'org.example.vector', True),
                    ('installed/UUID2/Delivery.app', 'org.example.delivery', True)):
                bundle = path / relative
                bundle.mkdir(parents=True)
                info = {'CFBundleIdentifier': identifier, 'CFBundleDisplayName': identifier.rsplit('.', 1)[-1]}
                if carplay:
                    info['UIApplicationSceneManifest'] = {'UISceneConfigurations': {
                        'CPTemplateApplicationSceneSessionRoleApplication': [{'UISceneDelegateClassName': 'AnyDelegate'}]}}
                (bundle / 'Info.plist').write_bytes(plistlib.dumps(info))
            harness = r'''
int main(int argc, const char **argv) {
    @autoreleasepool {
        NSDictionary *catalog = IOSApplicationsInDirectories(@[@(argv[1]), @(argv[2])]);
        assert(catalog.count == 3);
        assert(IOSAppSupportsCarPlay(catalog[@"org.example.vector"]));
        assert(IOSAppSupportsCarPlay(catalog[@"org.example.delivery"]));
        assert(!IOSAppSupportsCarPlay(catalog[@"org.example.utility"]));
        assert([catalog[@"org.example.delivery"][@"CFBundleDisplayName"] isEqual:@"delivery"]);
        assert([catalog[@"org.example.vector"][@"RuntimeBundlePath"] hasSuffix:@"UUID1/Vector.app"]);
        assert(catalog[@"com.autonavi.amap"] == nil);
    }
}
'''
            (path / 'catalog.m').write_text('#import <Foundation/Foundation.h>\n#include <assert.h>\n' + '\n'.join(helpers) + harness)
            subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation',
                            path / 'catalog.m', '-o', path / 'catalog'], check=True)
            subprocess.run([path / 'catalog', system, installed], check=True)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS XPC")
    def test_carplay_runtime_libraries_follow_scene_declarations_across_displays(self):
        source = (REPO / 'guest/runtime-manager/main.c').read_text()
        start = source.rindex('static char **application_environment(')
        helpers = source[start:source.index('\nstatic int run_manager(', start)]
        self.assertIn('carplay_application(', helpers)
        self.assertIn('application_runtime_environment(', helpers)
        registered = source[source.index('static int launch_registered('):source.index('static void handle_native(')]
        self.assertIn('application_runtime_environment(item->app', registered)
        self.assertNotIn('static int launch_app(', source)
        harness = r'''
#include <xpc/xpc.h>
extern xpc_object_t xpc_create_from_plist(const void *, size_t);
#include <assert.h>
#include <stdbool.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
extern char **environ;
'''+ helpers + r'''
static const char *libraries(char **environment) {
    for (size_t i=0; environment[i]; i++)
        if (!strncmp(environment[i], "DYLD_INSERT_LIBRARIES=", 22)) return environment[i]+22;
    return "";
}
static void check(const char *executable, char **extra, size_t count, bool expected) {
    char home[PATH_MAX], fixed[PATH_MAX], temporary[PATH_MAX], *owned=NULL;
    char **environment=application_runtime_environment(executable,"/data",home,fixed,temporary,extra,count,&owned);
    assert(environment);
    bool domains = false;
    for (size_t i=0; environment[i]; ++i)
        if (!strncmp(environment[i], "BSServiceDomains=", 17)) domains = true;
    assert(!domains);
    const char *value=libraries(environment);
    assert(strstr(value,"/custom.dylib"));
    const char *touch=strstr(value,"/usr/local/lib/libRuntimeTouch.dylib");
    const char *app=strstr(value,"/usr/local/lib/libRuntimeCarPlayApp.dylib");
    assert((touch != NULL) == expected);
    assert((app != NULL) == expected);
    if (touch) assert(!strstr(touch+1,"/usr/local/lib/libRuntimeTouch.dylib"));
    if (app) assert(!strstr(app+1,"/usr/local/lib/libRuntimeCarPlayApp.dylib"));
    free(environment);
    free(owned);
}
int main(int argc, const char **argv) {
    char *plain[]={"DYLD_INSERT_LIBRARIES=/custom.dylib"};
    unsetenv("IOSRUNTIME_EXTERNAL_DISPLAY");
    check(argv[1],plain,1,true);
    setenv("IOSRUNTIME_EXTERNAL_DISPLAY","1",1);
    check(argv[1],plain,1,true);
    check(argv[3],plain,1,true);
    check(argv[4],plain,1,true);
    check(argv[2],plain,1,false);
    char *disabled[]={"DYLD_INSERT_LIBRARIES=/custom.dylib","IOSRUNTIME_EXTERNAL_DISPLAY=0"};
    check(argv[1],disabled,2,true);
    char *existing[]={"DYLD_INSERT_LIBRARIES=/custom.dylib:/usr/local/lib/libRuntimeTouch.dylib"};
    check(argv[1],existing,1,true);
    setenv("IOSRUNTIME_EXTERNAL_DISPLAY","0",1);
    char *enabled[]={"DYLD_INSERT_LIBRARIES=/custom.dylib","IOSRUNTIME_EXTERNAL_DISPLAY=1"};
    check(argv[1],enabled,2,true);
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            for name, role in (('Navigation', 'CPTemplateApplicationSceneSessionRoleApplication'),
                               ('Reader', None),
                               ('Dashboard', 'CPTemplateApplicationDashboardSceneSessionRoleApplication'),
                               ('Cluster', 'CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication')):
                bundle = path / (name + '.app')
                bundle.mkdir()
                info = {'CFBundleIdentifier': 'org.example.' + name.lower(), 'CFBundleExecutable': name}
                if name == 'Reader': info['BSServiceDomains'] = {'org.example.reader': {}}
                if role:
                    info['UIApplicationSceneManifest'] = {'UISceneConfigurations': {
                        role: [{'UISceneDelegateClassName': 'AnyCoordinator'}]}}
                (bundle / 'Info.plist').write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
                (bundle / name).write_bytes(b'executable')
            (path / 'environment.c').write_text(harness)
            subprocess.run(['clang', '-std=c11', path / 'environment.c',
                            '-o', path / 'environment'], check=True)
            subprocess.run([path / 'environment', path / 'Navigation.app/Navigation', path / 'Reader.app/Reader',
                            path / 'Dashboard.app/Dashboard', path / 'Cluster.app/Cluster'],
                           check=True)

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
        start = script.index("scope=runtime-services")
        end = script.index("panel_port=0", start)
        snippet = script[start:end]
        result = subprocess.run([
            "bash", "-c",
            "set -euo pipefail\n"
            "app_ipa=; probe_program=; trace_system_container=0; scene_host_mode=none; "
            "output=/tmp; logging=trap,missing,load\n"
            f"mode={mode}\n" + snippet + "\nprintf '%s\\n' \"$scope\"",
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip().split(",")

    def test_carplay_modes_trace_audio_and_power_services(self):
        for mode in ("carplay", "carplay_desktop"):
            scope = self._runtime_trace_scope(mode)
            self.assertIn("runtime-services", scope, mode)
            self.assertIn("airplayd", scope, mode)
            self.assertIn("audiomxd", scope, mode)
            self.assertIn("powerd", scope, mode)
        scope = self._runtime_trace_scope("app")
        self.assertIn("backboardd", scope)
        self.assertNotIn("audiomxd", scope)
        self.assertNotIn("powerd", scope)

    def test_unknown_probe_option_is_rejected(self):
        result = subprocess.run(['bash', str(REPO / 'guest/runtime-render/test-backboard.sh'), '--unknown'],
                                env=dict(os.environ, ANDROID_SERIAL='fixture'), capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('usage:', result.stderr)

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
        trustd = (REPO / "guest/runtime-services/trust/main.m").read_text()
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
