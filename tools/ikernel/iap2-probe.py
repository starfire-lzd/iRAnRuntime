#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Accessory-side iAP2 protocol peer for the native accessoryd link.

The probe connects to the guest Bluetooth host-link byte stream and performs
the native iAP2 SYN handshake, replies to StartIdentification with accessory
IdentificationInformation, then exercises the native device authentication
request (default: deliberately invalid certificate -> 0xAA04 rejection).
`--auth-cert`/`--auth-key` can drive a pinned lab certificate for protocol
testing; native accessoryd still validates the real Apple MFi chain.
"""
import argparse
import hashlib
import json
from pathlib import Path
import socket
import struct
import ssl
import subprocess
import sys
import tempfile

SOP = b"\xff\x5a"
SYNC_PAYLOAD = bytes([
    0x01, 0x05, 0x10, 0x00, 0x07, 0xD0, 0x00, 0x16,
    0x1E, 0x03, 0x01, 0x00, 0x02,
])


def bluetooth_peer_metadata(address: str) -> bytes:
    schema = Path(__file__).resolve().parents[2] / "scripts/hostlink-bluetooth.json"
    magic = json.loads(schema.read_text())["constants"]["HL_BLUETOOTH_MAGIC"]
    return struct.pack("<IQ", magic, int(address.replace(":", ""), 16))


def checksum(data: bytes) -> int:
    return (0x100 - sum(data)) & 0xFF


def build_packet(control: int, seq: int, ack: int, session: int = 0,
                 payload: bytes = b"") -> bytes:
    length = 9 + (len(payload) + 1 if payload else 0)
    header = SOP + struct.pack(">HBBBB", length, control, seq, ack, session)
    header += bytes([checksum(header)])
    if payload:
        return header + payload + bytes([checksum(payload)])
    return header


def parse_packet(data: bytes):
    if len(data) < 9 or data[:2] != SOP:
        raise ValueError("not an iAP2 link packet")
    length, control, seq, ack, session = struct.unpack(">HBBBB", data[2:8])
    if length < 9 or len(data) < length:
        raise ValueError(f"bad iAP2 length {length} for {len(data)} bytes")
    packet = data[:length]
    if sum(packet[:9]) & 0xFF:
        raise ValueError("bad iAP2 header checksum")
    payload = b""
    if length > 9:
        payload = packet[9:-1]
        if sum(packet[9:]) & 0xFF:
            raise ValueError("bad iAP2 payload checksum")
    return {"control": control, "seq": seq, "ack": ack, "session": session,
            "payload": payload, "length": length}


def recv_packet(stream: socket.socket) -> bytes:
    header = b""
    while len(header) < 9:
        part = stream.recv(9 - len(header))
        if not part:
            raise EOFError("peer closed during header")
        header += part
    length = struct.unpack(">H", header[2:4])[0]
    if length < 9:
        raise ValueError(f"invalid packet length {length}")
    body = b""
    while len(body) < length - 9:
        part = stream.recv(length - 9 - len(body))
        if not part:
            raise EOFError("peer closed during payload")
        body += part
    return header + body


def tlvs(params) -> bytes:
    return b"".join(struct.pack(">HH", 4 + len(value), param_id) + value
                    for param_id, value in params)


def control_message(message_id: int, params=()) -> bytes:
    body = tlvs(params)
    return b"\x40\x40" + struct.pack(">HH", 6 + len(body), message_id) + body


def parse_tlvs(data: bytes):
    params = []
    offset = 0
    while offset + 4 <= len(data):
        length, param_id = struct.unpack(">HH", data[offset:offset + 4])
        if length < 4 or offset + length > len(data):
            raise ValueError(f"bad TLV length {length} at {offset}")
        params.append((param_id, data[offset + 4:offset + length]))
        offset += length
    if offset != len(data):
        raise ValueError("trailing TLV bytes")
    return params


def parse_control_messages(payload: bytes):
    messages = []
    offset = 0
    while offset + 6 <= len(payload):
        som, length, message_id = struct.unpack(">HHH", payload[offset:offset + 6])
        if som != 0x4040:
            raise ValueError(f"bad control SOM 0x{som:04x}")
        if length < 6 or offset + length > len(payload):
            raise ValueError(f"bad control length {length}")
        params = parse_tlvs(payload[offset + 6:offset + length])
        messages.append((message_id, params))
        offset += length
    if offset != len(payload):
        raise ValueError("trailing control bytes")
    return messages


def first_param(params, param_id: int):
    for current_id, value in params:
        if current_id == param_id:
            return value
    return None


def c_string(value: str) -> bytes:
    return value.encode("utf-8") + b"\x00"


def identification_information() -> bytes:
    ea_protocol = tlvs([
        (0, b"\x01"),
        (1, c_string("com.apple.test.iap2")),
        (2, b"\x00"),
    ])
    bluetooth = tlvs([
        (0, struct.pack(">H", 0)),
        (1, c_string("AndroidRuntime")),
        (2, b""),
        (3, b"\xaa\xbb\xcc\xdd\xee\xff"),
    ])
    wireless_carplay = tlvs([
        (0, struct.pack(">H", 1)),
        (1, c_string("WirelessCarPlay")),
        (2, b""),
        (4, b""),
    ])
    params = [
        (0, c_string("iAP2 Test Accessory")),
        (1, c_string("CarPlayLab1,1")),
        (2, c_string("AndroidRuntime")),
        (3, c_string("AR-IAP2-0001")),
        (4, c_string("1.0")),
        (5, c_string("1.0")),
        (6, b"".join(struct.pack(">H", m) for m in (0xAA01, 0xAA03, 0xAA06, 0xEA02, 0xEA03))),
        (7, b"".join(struct.pack(">H", m) for m in (0xAA00, 0xAA02, 0xAA04, 0xAA05, 0xEA00, 0xEA01))),
        (8, b"\x00"),
        (9, struct.pack(">H", 20)),
        (10, ea_protocol),
        (12, c_string("en")),
        (13, c_string("en")),
        (13, c_string("zh")),
        (17, bluetooth),
        (24, wireless_carplay),
    ]
    return control_message(0x1D01, params)


class Peer:
    def __init__(self, sock: socket.socket):
        self.sock = sock
        self.seq = 101
        self.ack = 0

    def send(self, message_id: int, params=()):
        payload = control_message(message_id, params)
        self.sock.sendall(build_packet(0x40, self.seq, self.ack, 1, payload))
        self.seq = (self.seq + 1) & 0xFF

    def recv_control(self):
        while True:
            packet = parse_packet(recv_packet(self.sock))
            if packet["session"] == 1 and packet["payload"]:
                self.ack = packet["seq"]
                self.sock.sendall(build_packet(0x40, self.seq, packet["seq"], packet["session"]))
                messages = parse_control_messages(packet["payload"])
                if messages:
                    return messages[0]

    def expect(self, message_id: int, label: str):
        current_id, params = self.recv_control()
        if current_id != message_id:
            raise SystemExit(f"expected {label} 0x{message_id:04x}, got 0x{current_id:04x} params={[(i, v.hex()) for i, v in params]}")
        print(f"[probe] {label}")
        return params


def load_certificate(path: str) -> bytes:
    raw = open(path, "rb").read()
    if raw.startswith(b"-----BEGIN"):
        return ssl.PEM_cert_to_DER_cert(raw.decode("ascii"))
    return raw


def sign_challenge(key_path: str, challenge: bytes) -> bytes:
    with tempfile.NamedTemporaryFile() as handle:
        handle.write(challenge)
        handle.flush()
        result = subprocess.run(
            ["openssl", "dgst", "-sha1", "-sign", key_path, handle.name],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return result.stdout


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--peer-address", required=True, help="Bluetooth address represented by this accessory peer")
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument("--auth-cert", help="PEM/DER accessory cert for pinned auth test")
    parser.add_argument("--auth-key", help="PEM private key signing the challenge")
    args = parser.parse_args()
    with socket.create_connection((args.host, args.port), timeout=args.timeout) as sock:
        sock.settimeout(args.timeout)
        sock.sendall(bluetooth_peer_metadata(args.peer_address))
        sock.sendall(build_packet(0x80, 100, 0, payload=SYNC_PAYLOAD))
        synack = parse_packet(recv_packet(sock))
        if synack["control"] != 0xC0 or len(synack["payload"]) != len(SYNC_PAYLOAD):
            raise SystemExit(f"unexpected SYN+ACK: {synack}")
        print(f"[probe] synack seq={synack['seq']} length={synack['length']} payload_ok=yes")
        sock.sendall(build_packet(0x40, 100, synack["seq"]))
        peer = Peer(sock)
        first_id, first_params = peer.recv_control()
        print(f"[probe] first control message 0x{first_id:04x}")

        def answer_identification():
            peer.send(0x1D01, parse_tlvs(identification_information()[6:]))
            peer.expect(0x1D02, "identification.accepted")
            print("[probe] identification.accepted=yes")

        if first_id == 0x1D00:
            print("[probe] identification.requested")
            answer_identification()
            auth_id, _ = peer.recv_control()
            if auth_id == 0xAA00:
                print("[probe] auth.certificate.requested")
                first_id = auth_id
            elif auth_id == 0x1D02:
                print("[probe] identification.accepted")
                print("[probe] iap2.handshake.completed auth.not_requested=yes")
                return 0
            else:
                print(f"[probe] expected auth.certificate.requested 0xAA00, got 0x{auth_id:04x}")
                return 1
        elif first_id != 0xAA00:
            raise SystemExit(f"expected identification.requested 0x1D00 or auth.certificate.requested 0xAA00, got 0x{first_id:04x}")

        if not args.auth_cert:
            peer.send(0xAA01, [(0, b"invalid-certificate")])
            peer.expect(0xAA04, "auth.failed")
            print("[probe] iap2.handshake.completed auth.rejected_invalid_certificate=yes")
            return 0

        if not args.auth_key:
            raise SystemExit("--auth-cert requires --auth-key")
        certificate = load_certificate(args.auth_cert)
        print(f"[probe] cert_sha256={hashlib.sha256(certificate).hexdigest()}")
        peer.send(0xAA01, [(0, certificate)])
        challenge_params = peer.expect(0xAA02, "auth.challenge.received")
        challenge = first_param(challenge_params, 0)
        if not challenge:
            raise SystemExit("missing challenge parameter")
        signature = sign_challenge(args.auth_key, challenge)
        peer.send(0xAA03, [(0, signature)])
        peer.expect(0xAA05, "auth.succeeded")
        if first_id == 0xAA00:
            peer.expect(0x1D00, "identification.requested")
            answer_identification()
        print("[probe] iap2.handshake.completed identification.accepted=yes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
