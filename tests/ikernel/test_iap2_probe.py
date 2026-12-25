import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("iap2_probe", ROOT / "tools/ikernel/iap2-probe.py")
iap2_probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(iap2_probe)


class Iap2ProbeTest(unittest.TestCase):
    def test_bluetooth_peer_metadata_carries_remote_address(self):
        import json
        import struct
        magic = json.loads((ROOT / "scripts/hostlink-bluetooth.json").read_text())["constants"]["HL_BLUETOOTH_MAGIC"]
        packet = iap2_probe.bluetooth_peer_metadata("12:34:56:78:9A:BC")
        self.assertEqual(len(packet), 12)
        self.assertEqual(struct.unpack("<IQ", packet), (magic, 0x123456789ABC))

    def test_syn_packet_matches_link_format(self):
        packet = iap2_probe.build_packet(0x80, 100, 0, payload=iap2_probe.SYNC_PAYLOAD)
        self.assertEqual(packet[:4], b"\xff\x5a\x00\x17")
        self.assertEqual(len(packet), 23)
        self.assertEqual(sum(packet[:9]) & 0xFF, 0)
        self.assertEqual(sum(packet[9:]) & 0xFF, 0)
        parsed = iap2_probe.parse_packet(packet)
        self.assertEqual(parsed["control"], 0x80)
        self.assertEqual(parsed["payload"], iap2_probe.SYNC_PAYLOAD)

    def test_control_session_message_round_trip(self):
        payload = iap2_probe.control_message(0x1D01, [(0x1F00, b"probe")])
        self.assertEqual(payload[:2], b"\x40\x40")
        packet = iap2_probe.build_packet(0x40, 101, 100, 1, payload)
        parsed = iap2_probe.parse_packet(packet)
        self.assertEqual((parsed["session"], parsed["ack"], parsed["seq"]), (1, 100, 101))
        self.assertEqual(parsed["payload"], payload)

    def test_bad_checksum_rejected(self):
        packet = bytearray(iap2_probe.build_packet(0x40, 100, 0))
        packet[-1] ^= 0xFF
        with self.assertRaises(ValueError):
            iap2_probe.parse_packet(bytes(packet))

    def test_identification_information_round_trip(self):
        payload = iap2_probe.identification_information()
        messages = iap2_probe.parse_control_messages(payload)
        self.assertEqual(len(messages), 1)
        message_id, params = messages[0]
        self.assertEqual(message_id, 0x1D01)
        self.assertEqual(iap2_probe.first_param(params, 0), b"iAP2 Test Accessory\x00")
        ea_protocols = [value for param_id, value in params if param_id == 10]
        self.assertEqual(len(ea_protocols), 1)
        nested = iap2_probe.parse_tlvs(ea_protocols[0])
        self.assertEqual(iap2_probe.first_param(nested, 1), b"com.apple.test.iap2\x00")
        self.assertEqual(len([value for param_id, value in params if param_id == 13]), 2)
        for param_id in (6, 7):
            values = [value for pid, value in params if pid == param_id]
            self.assertEqual(len(values), 1)
            self.assertEqual(len(values[0]) % 2, 0)
            ids = {int.from_bytes(values[0][i:i+2], "big") for i in range(0, len(values[0]), 2)}
            self.assertTrue(ids)
            self.assertFalse(ids & {0x1D00, 0x1D01, 0x1D05, 0x1D06})

    def test_control_message_rejects_bad_tlv_length(self):
        payload = b"\x40\x40\x00\x0a\xaa\x01\x00\x03\x00\x00"
        with self.assertRaises(ValueError):
            iap2_probe.parse_control_messages(payload)


if __name__ == "__main__":
    unittest.main()
