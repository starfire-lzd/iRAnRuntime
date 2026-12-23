import importlib.util
import struct
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("wifi_bridge", ROOT / "tools/ikernel/wifi-bridge.py")
wifi_bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wifi_bridge)

SAMPLE = """Wifi is enabled
Wifi is connected to "Inspire Creativity"
WifiInfo: SSID: "Inspire Creativity", BSSID: 54:f0:b1:a3:8d:a2, MAC: 06:af:95:c4:29:55, IP: /100.86.212.144, Security type: 9, Supplicant state: COMPLETED, RSSI: -62, Link speed: 573Mbps, Frequency: 5620MHz
"""


class WifiBridgeTest(unittest.TestCase):
    def test_network_report_keeps_local_prefix_when_cellular_is_default(self):
        source = SAMPLE + "17: wlan0    inet 192.168.3.20/24 brd 192.168.3.255\n"
        report = wifi_bridge.interface_report(source + "192.0.2.1 dev rmnet_data0\n")
        self.assertEqual(len(report), 104)
        self.assertEqual(report[:4], b"IDWN")
        self.assertEqual(report[24:32], bytes([192, 168, 3, 20, 255, 255, 255, 0]))
        self.assertEqual(struct.unpack_from("<I", report, 80)[0], (17 << 8) | 2)
        self.assertEqual(report[88:], bytes(16))
        report = wifi_bridge.interface_report(source + "192.0.2.1 via 192.168.3.1 dev wlan0\n"
                                             "default via 192.168.3.1 dev wlan0 table 1017\n")
        self.assertEqual(report[88:100], report[24:36])
        self.assertEqual(report[96:100], bytes([192, 168, 3, 1]))
        self.assertEqual(wifi_bridge.interface_report("Wifi is enabled")[24:36], bytes(12))

    def test_parse_connected_status(self):
        powered, assoc, ssid, bssid, rssi, freq, speed, security = wifi_bridge.parse_wifi_status(SAMPLE)
        self.assertEqual(powered, True)
        self.assertEqual(assoc, 1)
        self.assertEqual(ssid, b"Inspire Creativity")
        self.assertEqual(bssid, bytes.fromhex("54f0b1a38da2"))
        self.assertEqual((rssi, freq, speed, security), (-62, 5620, 573, 5))

    def test_packed_report_size_matches_kernel(self):
        self.assertEqual(wifi_bridge.REPORT.size, 88)
        payload = wifi_bridge.REPORT.pack(0x46574449, 1, 1, -62, 5620, 573, 0, 0, 0,
                                          len(b"x"), b"x", b"\0" * 6, 4, 0, 0, 0)
        magic, = struct.unpack_from("<I", payload)
        self.assertEqual(magic, 0x46574449)

    def test_command_and_scan_layout_matches_kernel(self):
        self.assertEqual(wifi_bridge.COMMAND.size, 124)
        self.assertEqual(wifi_bridge.SCAN_HEADER.size, 12)
        self.assertEqual(wifi_bridge.SCAN_ENTRY.size, 564)
        ip = 0x0100007f  # 127.0.0.1 in network order
        raw = wifi_bridge.COMMAND.pack(0x43574449, 7, 2, 0, 5, 3, b"\1\2\3\4\5\6",
                                       11, b"\0\0\0", b"CarAP".ljust(32, b"\0"),
                                       b"password123".ljust(64, b"\0"))
        cmd = wifi_bridge.unpack_command(raw)
        self.assertEqual((cmd["seq"], cmd["op"], cmd["ssid"]), (7, 2, "CarAP"))
        self.assertEqual(cmd["security"], 3)
        self.assertEqual(cmd["bssid"], b"\1\2\3\4\5\6")
        self.assertEqual(cmd["passphrase"], "password123")
        self.assertNotEqual(ip, 0)

    def test_discovery_layout_matches_kernel(self):
        self.assertEqual(wifi_bridge.DISCOVERY_MAGIC, 0x44574449)
        self.assertEqual(wifi_bridge.DISCOVERY_HEADER.size, 12)
        self.assertEqual(wifi_bridge.DISCOVERY_ENTRY.size, 248)
        payload = wifi_bridge.DISCOVERY_HEADER.pack(
            wifi_bridge.DISCOVERY_MAGIC, 3, 1)
        payload += wifi_bridge.DISCOVERY_ENTRY.pack(
            b"Apple-TV.local", b"Apple TV", b"_airplay._tcp",
            0x0100007f, 7000, 0)
        magic, seq, count = wifi_bridge.DISCOVERY_HEADER.unpack_from(payload)
        entry = wifi_bridge.DISCOVERY_ENTRY.unpack_from(payload, 12)
        self.assertEqual((magic, seq, count), (0x44574449, 3, 1))
        self.assertEqual(entry[0].split(b"\0", 1)[0], b"Apple-TV.local")
        self.assertEqual(entry[4], 7000)

    def test_parse_disabled_status(self):
        powered, assoc, ssid, *_ = wifi_bridge.parse_wifi_status("Wifi is disabled\n")
        self.assertEqual(powered, False)
        self.assertEqual(assoc, 0)
        self.assertEqual(ssid, b"")


if __name__ == "__main__":
    unittest.main()
