"""Virtual Bluetooth SDP / L2CAP / RFCOMM transport for CarPlay iAP2.

This is the host-side protocol engine used to exercise the virtual Bluetooth
accessory path without a physical HCI controller.  It implements the classic
L2CAP signalling channel, SDP (PSM 0x0001), and an RFCOMM multiplexer
(PSM 0x0003) with an iAP2 service record (UUID deca-fade-deca-deafdecacafe).
Payloads received on an RFCOMM data link are the iAP2 byte stream delivered to
the native guest accessoryd through the transport bridge.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Callable, Optional

IAP2_UUID = bytes.fromhex("00000000decafadedecadeafdecacafe")
L2CAP_SDP_PSM = 0x0001
L2CAP_RFCOMM_PSM = 0x0003
RFCOMM_CHANNEL = 1

SIG_CONNECTION_REQUEST = 0x02
SIG_CONNECTION_RESPONSE = 0x03
SIG_CONFIGURE_REQUEST = 0x04
SIG_CONFIGURE_RESPONSE = 0x05
SIG_DISCONNECTION_REQUEST = 0x06
SIG_DISCONNECTION_RESPONSE = 0x07

RFCOMM_SABM = 0x3F
RFCOMM_UA = 0x73
RFCOMM_DM = 0x0F
RFCOMM_DISC = 0x53
RFCOMM_UIH = 0xEF


def _l2cap(cid: int, payload: bytes) -> bytes:
    return len(payload).to_bytes(2, "little") + cid.to_bytes(2, "little") + payload


def _sig(code: int, ident: int, payload: bytes) -> bytes:
    return _l2cap(0x0001, bytes([code, ident]) + len(payload).to_bytes(2, "little") + payload)


def _de_uint(value: int) -> bytes:
    if value <= 0xFF:
        return bytes([0x08, value])
    if value <= 0xFFFF:
        return bytes([0x09]) + value.to_bytes(2, "big")
    return bytes([0x0A]) + value.to_bytes(4, "big")


def _de_uuid16(value: int) -> bytes:
    if value <= 0xFF:
        return bytes([0x19, value])
    return bytes([0x19]) + value.to_bytes(2, "big")


def _de_uuid128(value: bytes) -> bytes:
    assert len(value) == 16
    return b"\x1c" + value


def _de_seq(data: bytes) -> bytes:
    n = len(data)
    if n <= 0xFF:
        return bytes([0x36, n]) + data
    if n <= 0xFFFF:
        return bytes([0x37]) + n.to_bytes(2, "big") + data
    return bytes([0x3A]) + n.to_bytes(4, "big") + data


def _de_string(value: str) -> bytes:
    raw = value.encode()
    return bytes([0x25, len(raw)]) + raw


def _rspdulist(records: bytes) -> bytes:
    return b"\x35\x00" if not records else _de_seq(records)


def _attr_list(attrs: list[tuple[int, bytes]]) -> bytes:
    out = b""
    for ident, value in attrs:
        out += _de_uint(ident) + value
    return _de_seq(out)


def sdp_service_attributes() -> bytes:
    """Service record attributes for the iAP2 RFCOMM channel."""
    class_list = _de_seq(_de_uuid128(IAP2_UUID))
    # ProtocolDescriptorList: [ (L2CAP, PSM=3), (RFCOMM, channel=1) ]
    proto = _de_seq(
        _de_seq(_de_uuid16(0x0100) + b"\x09\x00\x03")
        + _de_seq(_de_uuid16(0x0003) + _de_uint(RFCOMM_CHANNEL))
    )
    return _attr_list([
        (0x0000, _de_uint(0x00010000)),
        (0x0001, class_list),
        (0x0004, proto),
        (0x0100, _de_string("iAP2")),
    ])


def sdp_response(pdu_id: int, txid: int, attrs: bytes) -> bytes:
    # ServiceSearchAttributeResponse(0x07) / ServiceAttributeResponse(0x05)
    # carry an attributeLists byte sequence directly.
    payload = attrs
    if pdu_id in (0x03, 0x05):
        payload = _attr_list([(0, _de_uint(0x00010000))])
    elif pdu_id == 0x07:
        payload = attrs
    return bytes([pdu_id]) + txid.to_bytes(2, "big") + (len(payload) + 2).to_bytes(2, "big") + (len(payload)).to_bytes(2, "big") + payload


@dataclass
class VirtualBluetoothTransport:
    """Byte-stream peer for one L2CAP link with SDP and RFCOMM mux."""

    on_channel_data: Callable[[int, bytes], None] = lambda dlci, payload: None
    on_channel_open: Callable[[int], None] = lambda dlci: None
    channel: int = RFCOMM_CHANNEL

    _sdp_cid: Optional[int] = None
    _rfcomm_cid: Optional[int] = None
    _next_cid: int = 0x0040
    _l2cap_pending: bytes = b""
    _dlci_open: bool = False

    def feed(self, data: bytes) -> bytes:
        """Consume bytes from the car and return bytes to send back."""
        buf = self._l2cap_pending + data
        out = bytearray()
        while len(buf) >= 4:
            length = int.from_bytes(buf[0:2], "little")
            if len(buf) < 4 + length:
                break
            cid = int.from_bytes(buf[2:4], "little")
            payload = buf[4:4 + length]
            buf = buf[4 + length:]
            out += self._handle(cid, payload)
        self._l2cap_pending = buf
        return bytes(out)

    def _handle(self, cid: int, payload: bytes) -> bytes:
        if cid == 0x0001:
            return self._handle_signal(payload)
        if cid == self._sdp_cid and payload:
            return _l2cap(cid, self._handle_sdp(payload))
        if cid == self._rfcomm_cid and payload:
            return _l2cap(cid, self._handle_rfcomm(payload))
        return b""

    def _handle_signal(self, payload: bytes) -> bytes:
        if len(payload) < 4:
            return b""
        code, ident, length = payload[0], payload[1], int.from_bytes(payload[2:4], "little")
        body = payload[4:4 + length]
        if code == SIG_CONNECTION_REQUEST and len(body) >= 4:
            psm = int.from_bytes(body[0:2], "little")
            scid = int.from_bytes(body[2:4], "little")
            if psm == L2CAP_SDP_PSM:
                self._sdp_cid = self._next_cid
                self._next_cid += 1
                dcid = self._sdp_cid
            elif psm == L2CAP_RFCOMM_PSM:
                self._rfcomm_cid = self._next_cid
                self._next_cid += 1
                dcid = self._rfcomm_cid
            else:
                return _sig(SIG_CONNECTION_RESPONSE, ident, scid.to_bytes(2, "little") + b"\x00\x00" + (0x0002).to_bytes(2, "little") + b"\x00\x00")
            resp = b"\x00\x00" + scid.to_bytes(2, "little") + dcid.to_bytes(2, "little") + (0x0000).to_bytes(2, "little") + b"\x00\x00"
            # ConnectionResponse: dcid, scid, result, status
            resp = dcid.to_bytes(2, "little") + scid.to_bytes(2, "little") + b"\x00\x00\x00\x00"
            out = bytearray(_sig(SIG_CONNECTION_RESPONSE, ident, resp))
            out += self._configure_req(dcid)
            return bytes(out)
        if code == SIG_CONFIGURE_REQUEST and len(body) >= 4:
            dcid = int.from_bytes(body[0:2], "little")
            return _sig(SIG_CONFIGURE_RESPONSE, ident, dcid.to_bytes(2, "little") + b"\x00\x00" + b"\x00\x00" + b"\x01\x02\xa0\x02")
        if code == SIG_DISCONNECTION_REQUEST and len(body) >= 4:
            dcid = int.from_bytes(body[0:2], "little")
            scid = int.from_bytes(body[2:4], "little")
            if dcid in (self._sdp_cid, self._rfcomm_cid):
                if dcid == self._sdp_cid: self._sdp_cid = None
                else: self._rfcomm_cid = None
            return _sig(SIG_DISCONNECTION_RESPONSE, ident, dcid.to_bytes(2, "little") + scid.to_bytes(2, "little"))
        return b""

    def _configure_req(self, dcid: int) -> bytes:
        # Request 1024-byte MTU toward the peer.
        options = b"\x01\x02\x00\x04"
        return _sig(SIG_CONFIGURE_REQUEST, 0x41, dcid.to_bytes(2, "little") + b"\x00\x00" + options)

    def _handle_sdp(self, payload: bytes) -> bytes:
        if len(payload) < 5:
            return b""
        pdu = payload[0]
        txid = int.from_bytes(payload[1:3], "big")
        plen = int.from_bytes(payload[3:5], "big")
        body = payload[5:5 + plen]
        attrs = sdp_service_attributes()
        if pdu == 0x06:  # ServiceSearchAttributeRequest
            return sdp_response(0x07, txid, attrs)
        if pdu == 0x04:  # ServiceAttributeRequest
            return sdp_response(0x05, txid, attrs)
        if pdu == 0x02:  # ServiceSearchRequest
            records = _de_uint(0x00010000)
            return bytes([0x03]) + txid.to_bytes(2, "big") + (len(records) + 2).to_bytes(2, "big") + len(records).to_bytes(2, "big") + records
        return b""

    def _handle_rfcomm(self, payload: bytes) -> bytes:
        if len(payload) < 3:
            return b""
        address = payload[0]
        control = payload[1]
        off = 2
        length = payload[off]
        off += 1
        if length & 1:
            length >>= 1
        else:
            if len(payload) < off + 1:
                return b""
            length = (length >> 1) | (payload[off] << 7)
            off += 1
        data = payload[off:off + length]
        dlci = address >> 2
        if control == RFCOMM_SABM:
            self._dlci_open = True
            self.on_channel_open(dlci)
            return bytes([address, RFCOMM_UA, 0x01])
        if control == RFCOMM_DISC:
            self._dlci_open = False
            return bytes([address, RFCOMM_UA, 0x01])
        if control == RFCOMM_UIH:
            self.on_channel_data(dlci, data)
        return b""


def open_rfcomm_dlci(transport: VirtualBluetoothTransport, channel: int = RFCOMM_CHANNEL) -> bytes:
    """Build an SABM frame for *channel*; feed it into transport.feed()."""
    address = (channel << 2) | 0x01
    return bytes([address, RFCOMM_SABM, 0x01])


def ui_h_frame(dlci: int, payload: bytes) -> bytes:
    address = (dlci << 2) | 0x01
    length = len(payload)
    if length <= 127:
        len_bytes = bytes([(length << 1) | 1])
    else:
        len_bytes = bytes([(length << 1) & 0xFE, (length >> 7) & 0xFF])
    return bytes([address, RFCOMM_UIH]) + len_bytes + payload
