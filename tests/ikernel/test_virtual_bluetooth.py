import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("virtual_bluetooth", ROOT / "tools/ikernel/virtual-bluetooth.py")
vb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vb)


class VirtualBluetoothTests(unittest.TestCase):
    def _l2cap(self, cid, payload):
        return len(payload).to_bytes(2, "little") + cid.to_bytes(2, "little") + payload

    def _connect(self, transport, psm, scid=0x0040, ident=1):
        req = bytes([vb.SIG_CONNECTION_REQUEST, ident]) + (4).to_bytes(2, "little") + psm.to_bytes(2, "little") + scid.to_bytes(2, "little")
        return transport.feed(self._l2cap(1, req))

    def test_sdp_exposes_iap2_rfcomm_record(self):
        transport = vb.VirtualBluetoothTransport()
        resp = self._connect(transport, vb.L2CAP_SDP_PSM)
        self.assertEqual(resp[4], vb.SIG_CONNECTION_RESPONSE)
        dcid = int.from_bytes(resp[8:10], "little")
        req = bytes([0x06]) + (1).to_bytes(2, "big") + (3).to_bytes(2, "big") + (1).to_bytes(2, "big") + (0x0001).to_bytes(2, "big")
        out = transport.feed(self._l2cap(dcid, req))
        sdp_payload = out[4:]
        self.assertEqual(sdp_payload[0], 0x07)
        self.assertIn(vb.IAP2_UUID, sdp_payload)
        self.assertIn(b"\x09\x00\x03", sdp_payload)

    def test_rfcomm_signalling_and_iuh_payload(self):
        received = []
        opened = []
        transport = vb.VirtualBluetoothTransport(on_channel_data=lambda d, p: received.append((d, p)), on_channel_open=opened.append)
        resp = self._connect(transport, vb.L2CAP_RFCOMM_PSM)
        self.assertEqual(resp[4], vb.SIG_CONNECTION_RESPONSE)
        dcid = int.from_bytes(resp[8:10], "little")
        sabm = vb.open_rfcomm_dlci(transport, 1)
        out = transport.feed(self._l2cap(dcid, sabm))
        self.assertEqual(opened, [1])
        self.assertIn(bytes([vb.RFCOMM_UA]), out)
        transport.feed(self._l2cap(dcid, vb.ui_h_frame(1, b"\x40\x40iAP2")))
        self.assertEqual(received, [(1, b"\x40\x40iAP2")])

    def test_rejects_unknown_psm(self):
        transport = vb.VirtualBluetoothTransport()
        resp = self._connect(transport, 0x9999)
        self.assertEqual(resp[4], vb.SIG_CONNECTION_RESPONSE)
        self.assertIn(b"\x02\x00", resp[-4:])


if __name__ == "__main__":
    unittest.main()
