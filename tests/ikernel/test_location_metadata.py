# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import unittest
import subprocess
import sys
import tempfile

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
        self.assertNotIn("return !value.isMock();", source)
        self.assertIn('extras.getBoolean("isExternalAccessory", false)', source)
        self.assertIn("if (LocationManager.GPS_PROVIDER.equals(provider)) return 1;", source)
        self.assertIn("if (LocationManager.FUSED_PROVIDER.equals(provider)) return 3;", source)
        for key in ("provider", "source", "accessory", "gnssVisible", "gnssUsed", "gnssMaxCn0", "gnssMeanCn0", "gnssMask"):
            self.assertIn('"%s"' % key, source)
        self.assertIn("value.hasVerticalAccuracy()", source)
        self.assertIn("value.hasBearingAccuracy()", source)
        self.assertIn("value.hasSpeedAccuracy()", source)

    @unittest.skipUnless(sys.platform == "darwin", "需要 CoreLocation")
    def test_native_fix_metadata(self):
        source = (REPO / "guest/runtime-services/location/service.m").read_text()
        convert = source[source.index("static CLLocationSourceInformation *sourceFromFix"):source.index("static void sourceEvent")]
        harness = "#import <CoreLocation/CoreLocation.h>\n" + convert + r"""
int main(void) {
    @autoreleasepool {
        NSArray *values = @[@12,@34,@2,@30,@4,@5,@6,@7,@8,@123,@1];
        CLLocation *fix = locationFromFix(values);
        NSCAssert(fix.coordinate.latitude == 12 && fix.coordinate.longitude == 34, @"coordinate");
        NSCAssert(fix.courseAccuracy == 6 && fix.speedAccuracy == 8, @"accuracy");
        NSCAssert(fix.timestamp.timeIntervalSince1970 == 123, @"timestamp");
        NSCAssert(fix.sourceInformation.isSimulatedBySoftware && !fix.sourceInformation.isProducedByAccessory, @"device");
        values = @[@12,@34,@2,@30,@4,@5,@6,@7,@8,@123,@0];
        CLLocationSourceInformation *source = sourceFromFix([values arrayByAddingObjectsFromArray:@[@1,@3]]);
        NSCAssert(source.isProducedByAccessory, @"accessory");
    }
}
"""
        with tempfile.TemporaryDirectory() as directory:
            code = Path(directory) / "fix.m"
            code.write_text(harness)
            binary = code.with_suffix("")
            subprocess.run(["clang", "-fobjc-arc", "-framework", "Foundation", "-framework", "CoreLocation",
                            code, "-o", binary], check=True)
            subprocess.run([binary], check=True, timeout=5)


def load_tests(loader, tests, pattern):
    for name in ("test_source.py", "test_synchronous.py"):
        tests.addTests(unittest.TestLoader().discover(str(REPO / "guest/runtime-services/location"), pattern=name,
                                       top_level_dir=str(REPO / "guest/runtime-services/location")))
    return tests


if __name__ == "__main__":
    unittest.main()
