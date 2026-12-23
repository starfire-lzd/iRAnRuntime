# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class TrustLifecycleTest(unittest.TestCase):
    def test_panel_binding_survives_background(self):
        source = (ROOT / 'app/src/debug/java/dev/iosruntime/ikernel/NativePanelActivity.java').read_text()
        self.assertIn('trustBound = bindService(new Intent(this, AndroidTrustService.class),', source)
        self.assertIn('trustConnection, BIND_AUTO_CREATE)', source)
        destroy = source.index('@Override protected void onDestroy()')
        self.assertNotIn('unbindService(trustConnection)', source[:destroy])
        self.assertIn('if (trustBound)', source[destroy:])
        self.assertIn('unbindService(trustConnection)', source[destroy:])

    def test_service_binding_and_listener_cleanup(self):
        source = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/AndroidTrustService.java').read_text()
        self.assertIn('onBind(Intent intent) { return binder; }', source)
        self.assertIn('synchronized (this) {\n                    if (destroyed) return;', source)
        self.assertIn('synchronized void onDestroy()', source)
        self.assertIn('destroyed = true;', source)
        self.assertIn('server.close()', source)
        self.assertIn('requests.shutdownNow()', source)


if __name__ == '__main__':
    unittest.main()
