# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


class LocationWorkspaceContract(unittest.TestCase):
    def test_restart_notification_follows_both_location_endpoints(self):
        service = (ROOT / 'guest/runtime-services/location/service.m').read_text()
        start = service.split('int runtime_location_start(void) {')[1].split('void runtime_location_stop')[0]
        ready = start.index('notify_post("com.apple.locationd.started")')
        self.assertLess(start.index('runtime_xpc_listener_start('), ready)
        self.assertLess(start.index('runtime_location_sync_start()'), ready)

    def test_panel_switch_preserves_workspace_listener(self):
        service = (JAVA / 'RuntimeService.java').read_text()
        panel = (JAVA / 'NativePanelActivity.java').read_text()
        self.assertIn('private static AndroidLocationBridge workspaceLocation;', service)
        self.assertIn('locationBridge(this).setWorkspaceActive(true);', service)
        self.assertIn('if (bundled) locationBridge = RuntimeService.locationBridge(this);', panel)
        self.assertIn('locationBridge.unbind(this);', panel)
        self.assertNotIn('locationBridge.close()', panel)
        self.assertIn('closeLocationBridge();\n            session = null;', service)

    def test_location_uses_workspace_while_sensors_follow_visible_panels(self):
        bridge = (JAVA / 'AndroidLocationBridge.java').read_text()
        self.assertIn('return foreground || workspaceActive && backgroundAuthorized;', bridge)
        self.assertIn('foreground = panels.containsValue(true);', bridge)
        self.assertIn('updating = locationActive() &&', bridge)
        for sensor in ('heading', 'motion', 'altimeter'):
            self.assertIn(sensor + ' = foreground &&', bridge)
        self.assertIn('if (!locationActive() || !updating || authorization() != 4) return;', bridge)

    def test_permissions_and_provider_changes_republish_authorization(self):
        bridge = (JAVA / 'AndroidLocationBridge.java').read_text()
        self.assertIn('operations.startWatchingMode(op, context.getPackageName(), permissionsChanged)' , bridge)
        self.assertIn('LocationManager.MODE_CHANGED_ACTION', bridge)
        changed = bridge.split('private void permissionChanged()', 1)[1].split('private boolean locationActive()', 1)[0]
        self.assertIn('refresh(); broadcastState();', changed)
        self.assertIn('if (!gnssRegistered)', bridge)
        self.assertIn('if (!gnssMeasurementsRegistered)', bridge)
        self.assertIn('stopWatchingMode(permissionsChanged)', bridge)
        self.assertIn('context.unregisterReceiver(providerChanged)', bridge)
        self.assertIn('context = owner.getApplicationContext();', bridge)

    def test_background_requires_subscription_permission_and_foreground_type(self):
        bridge = (JAVA / 'AndroidLocationBridge.java').read_text()
        service = (JAVA / 'RuntimeService.java').read_text()
        guest = (ROOT / 'guest/runtime-services/location/service.m').read_text()
        self.assertIn('workspaceActive && authorized && peers.stream().anyMatch(peer -> peer.location && peer.background)', bridge)
        self.assertIn('backgroundAuthorized = backgroundForeground.test(background) && background;', bridge)
        self.assertIn('FOREGROUND_SERVICE_TYPE_LOCATION', service)
        self.assertIn('startForeground(1, runtimeNotification, types)', service)
        self.assertIn('[state[@"backgroundAuthorized"] boolValue]', guest)
        self.assertIn('enabled && heading, enabled && background', guest)


if __name__ == '__main__':
    unittest.main()
