# SPDX-License-Identifier: GPL-3.0-or-later
import struct
import unittest

from location_trace import analyze, decode, precision_pairs


def record(size=156, **updates):
    # 偏移独立取自 locationd/02-client-location.md 与 09-simulator.md。
    fields = {
        "suitability": ("i", 0, 4, 65535),
        "coordinate": ("2d", 4, 8, (39.9042, 116.4074)),
        "horizontalAccuracy": ("d", 20, 24, 5.0),
        "altitude": ("d", 28, 32, 20.0),
        "verticalAccuracy": ("d", 36, 40, -1.0),
        "speed": ("d", 44, 64, 4.0),
        "speedAccuracy": ("d", 52, 72, 0.5),
        "course": ("d", 60, 80, 120.0),
        "courseAccuracy": ("d", 68, 88, 2.0),
        "timestamp": ("d", 76, 96, 800000000.0),
        "confidence": ("i", 84, 104, 100),
        "lifespan": ("d", 88, 108, 2.0),
        "type": ("i", 96, 116, 3),
        "rawCoordinate": ("2d", 100, 120, (39.9042, 116.4074)),
        "rawCourse": ("d", 116, 136, -1.0),
        "floor": ("i", 124, 144, 2147483647),
        "integrity": ("I", 128, 148, 0x80000001),
        "referenceFrame": ("i", 132, 152, 1),
        "rawReferenceFrame": ("i", 136, 156, 2),
        "signalEnvironmentType": ("i", 140, 160, 3),
        "ellipsoidalAltitude": ("d", 144, 164, 30.0),
        "fromSimulationController": ("B", 152, 172, 1),
    }
    data = bytearray(size)
    expected = {}
    for name, (fmt, firmware, simulator, default) in fields.items():
        value = updates.get(name, default)
        values = value if isinstance(value, tuple) else (value,)
        struct.pack_into("<" + fmt, data, firmware if size == 156 else simulator, *values)
        expected[name] = list(value) if isinstance(value, tuple) else value
    return data.hex(), expected


def fix(**updates):
    data, values = record(**updates)
    return {"timestamp": values["timestamp"], "coordinate": values["coordinate"],
            "horizontalAccuracy": values["horizontalAccuracy"], "simulated": True,
            "accessory": True, "bytes": data}


def row(event, batch=1, location=None, auth=4, accuracy=0):
    return {"event": event, "time": 800000010.0, "auth": auth,
            "accuracy": accuracy, "batch": batch, "fix": location}


class LocationTraceDecodeTest(unittest.TestCase):
    def test_both_documented_layouts_decode_all_native_fields(self):
        for size in (156, 176):
            with self.subTest(size=size):
                data, expected = record(size)
                result = decode(data)
                for name, value in expected.items():
                    self.assertEqual(result[name], value, name)

    def test_unknown_layout_is_not_guessed(self):
        for size in (0, 155, 157, 175, 177, 192):
            with self.subTest(size=size):
                with self.assertRaises(ValueError):
                    decode("00" * size)


class LocationTraceAnalysisTest(unittest.TestCase):
    def test_cache_and_new_manager_match_any_callback_in_batch(self):
        first = fix(timestamp=800000000.0)
        last = fix(timestamp=800000001.0)
        rows = [row("callback", location=first), row("callback", location=last),
                row("cache", location=first), row("new", location=last), row("cache")]
        result = analyze(rows)
        self.assertEqual(len(result), len(rows))
        self.assertEqual([item["match"] for item in result[2:]],
                         ["matched", "matched", "empty"])
        self.assertEqual(result[2]["changes"], [])
        self.assertEqual(result[3]["changes"], [])

    def test_timestamp_tolerance_and_field_changes(self):
        original = fix()
        changed = fix(timestamp=800000000.0005, lifespan=1.988, rawCourse=90.0)
        too_late = fix(timestamp=800000000.002)
        result = analyze([row("callback", location=original), row("new", location=changed),
                          row("cache", location=too_late)])
        self.assertEqual(result[1]["match"], "matched")
        self.assertEqual(set(result[1]["changes"]), {"lifespan", "rawCourse"})
        self.assertEqual(result[2]["match"], "unmatched")

    def test_batches_and_restarts_do_not_reuse_old_callbacks(self):
        location = fix()
        result = analyze([row("callback", location=location),
                          row("cache", batch=2, location=location),
                          row("start"), row("cache", location=location)])
        self.assertEqual(result[1]["match"], "unmatched")
        self.assertEqual(result[3]["match"], "unmatched")

    def test_revoked_callback_and_reduced_raw_coordinates_are_reported(self):
        location = fix(rawCoordinate=(39.9, 116.4))
        error = row("error", auth=2)
        error["code"] = 1
        rows = [row("background"), row("authorization", auth=2), error,
                row("callback", location=location, auth=2, accuracy=1), row("foreground")]
        result = analyze(rows)
        self.assertEqual(len(result), len(rows))
        self.assertTrue(result[3]["background"])
        self.assertFalse(result[4]["background"])
        self.assertEqual(result[3]["sampleSinceDenied"], -10)
        self.assertIn("unauthorized", result[3]["warnings"])
        self.assertIn("reduced-raw-diff", result[3]["warnings"])

    def test_authorized_callbacks_do_not_warn_and_null_bytes_are_explicit(self):
        for auth in (3, 4):
            with self.subTest(auth=auth):
                result = analyze([row("callback", location=fix(), auth=auth)])
                self.assertNotIn("unauthorized", result[0]["warnings"])
                self.assertNotIn("reduced-raw-diff", result[0]["warnings"])
        location = fix()
        location["bytes"] = None
        result = analyze([row("callback", location=location)])
        self.assertIn("unknown-layout", result[0]["warnings"])


class LocationTracePrecisionTest(unittest.TestCase):
    def sample(self, accuracy, coordinate=(0.0, 0.0), raw=(0.0, 0.0)):
        location = fix(coordinate=coordinate, rawCoordinate=raw, fromSimulationController=0)
        location.update(simulated=False, accessory=False)
        return row("callback", location=location, accuracy=accuracy)

    def test_distances_compare_public_and_raw_to_full_coordinate(self):
        full = self.sample(0)
        reduced = self.sample(1, coordinate=(0.0, 0.01), raw=(0.0, 0.002))
        pairs = list(precision_pairs(analyze([full, reduced])))
        self.assertEqual(len(pairs), 1)
        pair = pairs[0]
        self.assertAlmostEqual(pair["publicMetres"], 1111.9493, places=3)
        self.assertAlmostEqual(pair["rawMetres"], 222.3899, places=3)
        self.assertEqual(pair["fullAccuracy"], 5.0)
        self.assertEqual(pair["reducedAccuracy"], 5.0)

    def test_invalid_authorization_simulation_and_stale_samples_are_excluded(self):
        for reason in ("authorization", "simulated", "stale", "accessory", "accuracy", "bytes"):
            with self.subTest(reason=reason):
                full, reduced = self.sample(0), self.sample(1)
                if reason == "authorization":
                    reduced["auth"] = 2
                elif reason in ("simulated", "accessory"):
                    reduced["fix"][reason] = True
                elif reason == "stale":
                    reduced["time"] += 16.0
                elif reason == "accuracy":
                    reduced["fix"]["horizontalAccuracy"] = -1.0
                else:
                    reduced["fix"]["bytes"] = None
                with self.assertRaises(ValueError):
                    list(precision_pairs(analyze([full, reduced])))

    def test_cached_full_fix_after_precision_switch_is_not_a_reduced_sample(self):
        rows = [self.sample(0), row("authorization", accuracy=1), self.sample(1)]
        with self.assertRaises(ValueError):
            list(precision_pairs(analyze(rows)))

    def test_full_reference_is_nearest_valid_callback(self):
        full = self.sample(0)
        older = self.sample(0, coordinate=(0.0, 0.5))
        older["time"] -= 4.0
        reduced = self.sample(1, coordinate=(0.0, 0.01))
        pair, = precision_pairs(analyze([older, full, reduced]))
        self.assertEqual(pair["fullTime"], full["time"])
        self.assertAlmostEqual(pair["publicMetres"], 1111.9493, places=3)


if __name__ == "__main__":
    unittest.main()
