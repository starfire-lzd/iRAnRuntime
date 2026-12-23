# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import unittest

REPO = Path(__file__).resolve().parents[2]


class LocationMetadataContract(unittest.TestCase):
    def test_android_bridge_collects_real_source_and_gnss_metadata(self):
        source = (REPO / "app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java").read_text()
        self.assertIn("GnssStatus.Callback", source)
        self.assertIn("registerGnssStatusCallback", source)
        self.assertIn("registerGnssMeasurementsCallback", source)
        self.assertIn('"gnssSatellites"', source)
        self.assertIn('"gnssMeasurements"', source)
        self.assertIn('"gnssClock"', source)
        self.assertIn("isExternalAccessory", source)
        self.assertIn("return !value.isMock();", source)
        self.assertIn("if (LocationManager.GPS_PROVIDER.equals(provider)) return 1;", source)
        self.assertIn("if (LocationManager.FUSED_PROVIDER.equals(provider)) return 3;", source)
        for key in ("provider", "source", "accessory", "gnssVisible", "gnssUsed", "gnssMaxCn0", "gnssMeanCn0", "gnssMask"):
            self.assertIn('"%s"' % key, source)
        self.assertIn("value.hasVerticalAccuracy()", source)
        self.assertIn("value.hasBearingAccuracy()", source)
        self.assertIn("value.hasSpeedAccuracy()", source)

    def test_guest_bridge_preserves_accessory_flag_and_old_payloads(self):
        bridge = (REPO / "guest/runtime-location/bridge.m").read_text()
        location = (REPO / "guest/location.m").read_text()
        self.assertIn("latest[13]", bridge)
        self.assertIn("values.count < expected", bridge)
        self.assertIn('event[@"meta"]', bridge)
        self.assertIn("andExternalAccessoryState:fix[11]!=0", location)
        self.assertIn("double fix[13]", location)
        self.assertIn("isProducedByAccessory", (REPO / "tests/ikernel/location-service.m").read_text())
        self.assertIn("CLLocation (IOSRuntimeExternalGNSS)", location)
        self.assertIn("iosruntime_externalGNSS", location)
        self.assertIn("objc_setAssociatedObject(location", location)
        self.assertIn("char line[65536]", bridge)


if __name__ == "__main__":
    unittest.main()
