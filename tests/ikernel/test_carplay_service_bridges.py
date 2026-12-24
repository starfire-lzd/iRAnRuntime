import os
import subprocess
import tempfile
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class CarplayServiceBridgesTest(unittest.TestCase):
    def test_service_start_and_owned_cleanup(self):
        script = (ROOT / 'guest/runtime-render/test-backboard.sh').read_text()
        self.assertIn('--ez carplay_bridges_only true --es bridge_owner', script)
        self.assertIn("trap 'cleanup_bridges; cleanup;", script)
        self.assertIn('cleanup_bridges\ntrap - EXIT', script)
        self.assertIn('elif [[ $mode == carplay ||', script)

    def test_headless_lifecycle(self):
        java = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/NativePanelActivity.java').read_text()
        self.assertLess(java.index('if (getIntent().getBooleanExtra("carplay_bridges_only"'), java.index('panel = new PanelView()'))
        self.assertIn('previousBridges != intent.getBooleanExtra', java)
        self.assertIn('unregisterReceiver(bridgeStop)', java)
        self.assertIn('private final HostDevices devices = new HostDevices()', java)
        self.assertIn('wirelessDevices.start(wifiBridge)', java)
        self.assertIn('wirelessDevices.start(bluetoothBridge)', java)
        self.assertIn('devices.start(panelLink)', java)
        self.assertIn('devices.close()', java)
        self.assertIn('wirelessDevices.close()', java)
        self.assertIn('devices.start(locationBridge)', java)
        self.assertIn('locationBridge.resume(this)', java)
        self.assertIn('locationBridge.pause(this)', java)
        wireless = java.split('private void startCarplayBridges()')[1].split('@Override')[0]
        self.assertIn('new HostDevices()', wireless)
        self.assertNotIn('new AudioLink(', wireless)
        self.assertIn('if (!bundled) devices.start(new AudioLink(endpoints.path("audio")))', java)
        service = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/RuntimeService.java').read_text()
        self.assertEqual(service.count('new AudioLink('), 1)
        self.assertIn('devices.start(new AudioLink(endpoints.path("audio")));', service)
        self.assertLess(service.index('new AudioLink('), service.index('guest.waitFor()'))
        self.assertIn('Manifest.permission.BLUETOOTH_CONNECT', wireless)
        self.assertIn('android.permission.NEARBY_WIFI_DEVICES', wireless)
        self.assertIn('Manifest.permission.ACCESS_FINE_LOCATION', wireless)

    def test_location_foreground_bridge_lifetime(self):
        java = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/NativePanelActivity.java').read_text()
        create = java.split('public void onCreate(Bundle state)')[1].split('private void startCarplayBridges')[0]
        headless = create.split('if (getIntent().getBooleanExtra("carplay_bridges_only", false))')[1].split('getWindow()')[0]
        self.assertNotIn('startCarplayBridges()', headless)
        self.assertNotIn('moveTaskToBack', headless)
        resume = java.split('@Override protected void onResume()')[1].split('@Override protected void onPause()')[0]
        self.assertIn('ACCESS_FINE_LOCATION', resume)
        self.assertIn('bindService(new Intent(this, CarplayBridgeLocationService.class)', resume)
        self.assertNotIn('requestPermissions', resume)
        connected = java.split('bridgeLocationConnection =')[1].split('private boolean trustBound')[0]
        self.assertLess(connected.index('.isReady()'), connected.index('startCarplayBridges('))
        self.assertLess(connected.index('startCarplayBridges('), connected.index('moveTaskToBack(true)'))
        destroy = java.split('@Override protected void onDestroy()')[1]
        self.assertLess(destroy.index('stopped = true'), destroy.index('devices.close()'))
        self.assertLess(destroy.index('devices.close()'), destroy.index('unbindService(bridgeLocationConnection)'))
        self.assertLess(destroy.index('devices.close()'), destroy.index('bluetoothBridge = null'))
        permission = java.split('public void onRequestPermissionsResult(')[1].split('@Override protected void onDestroy()')[0]
        self.assertIn('bridge.hasConnectPermission()', permission)
        self.assertIn('wirelessDevices.start(bridge)', permission)
        self.assertNotIn('bridge.start()', permission)

    def test_location_service_is_debug_scoped_and_separate(self):
        manifest = (ROOT / 'app/src/debug/AndroidManifest.xml').read_text()
        service = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/CarplayBridgeLocationService.java').read_text()
        self.assertIn('android.permission.FOREGROUND_SERVICE_LOCATION', manifest)
        self.assertNotIn('android.permission.POST_NOTIFICATIONS', manifest)
        self.assertNotIn('manager.areNotificationsEnabled()', service)
        self.assertNotIn('NotificationManager.IMPORTANCE_NONE', service)
        self.assertIn('android:foregroundServiceType="location"', manifest)
        self.assertIn('ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION', service)
        self.assertIn('startForeground(2,', service)
        self.assertIn('stopForeground(STOP_FOREGROUND_REMOVE)', service)
        self.assertNotIn('RuntimeService', service)
        self.assertNotIn('PendingIntent', service)
        self.assertNotIn('ACCESS_BACKGROUND_LOCATION', manifest)
        self.assertNotIn('CarplayBridgeLocationService', (ROOT / 'app/src/main/AndroidManifest.xml').read_text())


class CarplayKernelSelectionTest(unittest.TestCase):
    def test_default_and_explicit_kernel(self):
        script = (ROOT / 'scripts/run-carplay.sh').read_text()
        start = script.index('if [[ $prepared_device == 0 ||')
        end = script.index('baseline=', start)
        fragment = script[start:end]
        with tempfile.TemporaryDirectory() as directory:
            repo = pathlib.Path(directory)
            default = repo / 'app/build/ikernel/ikernel'
            default.parent.mkdir(parents=True)
            default.write_text('#!/bin/sh\n')
            default.chmod(0o755)
            env = dict(os.environ, repo=str(repo), prepared_device='0')
            env.pop('IKERNEL', None)
            command = fragment + '\nprintf "%s" "$IKERNEL"'
            result = subprocess.run(['bash', '-c', command], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, str(default))
            default.unlink()
            result = subprocess.run(['bash', '-c', command], env=dict(env, prepared_device='1'),
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, '')
            env['IKERNEL'] = str(default.parent / 'custom')
            result = subprocess.run(['bash', '-c', command], env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(env['IKERNEL'], result.stderr)
            self.assertIn('./gradlew :app:buildIkernel', result.stderr)
            pathlib.Path(env['IKERNEL']).write_text('#!/bin/sh\n')
            pathlib.Path(env['IKERNEL']).chmod(0o755)
            result = subprocess.run(['bash', '-c', command], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, env['IKERNEL'])

    def test_bridge_startup_failures(self):
        script = (ROOT / 'guest/runtime-render/test-backboard.sh').read_text()
        fragment = script.split('# carplay-bridge-verdict:begin')[1].split('# carplay-bridge-verdict:end')[0]
        with tempfile.TemporaryDirectory() as directory:
            log = pathlib.Path(directory) / 'guest.log'
            for message, expected in [('[ACCTransport] open /dev/idroid-bt failed', 1),
                                      ('wifi link: cannot listen on port 37002', 1),
                                      ('[CarPlay] service.ready', 0)]:
                log.write_text(message + '\n')
                result = subprocess.run(['bash', '-c', fragment], env=dict(os.environ, output=directory), capture_output=True)
                self.assertEqual(result.returncode, expected, message)
