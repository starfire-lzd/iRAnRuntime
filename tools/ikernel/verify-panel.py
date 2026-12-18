#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify the UIKit redraw fixture on an isolated iDroid IDFB panel link."""

import argparse
import json
import socket
import struct
import sys
import time
import zlib
from pathlib import Path

FRAME, POWER, SENSOR = b"IDFB", b"IDPW", b"IDSR"
NATIVE_PICTURES = struct.pack("<4sIIII", b"IDNP", 1, 0, 0, 0)
COLORS = {
    "red": (220, 50, 47),
    "green": (37, 171, 80),
    "blue": (40, 109, 224),
}
PATTERN = ("red", "green", "blue", "red")
MIN_SPAN = 0.65


def read_exact(sock, size, deadline):
    data = bytearray()
    while len(data) < size:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("panel capture timed out")
        sock.settimeout(remaining)
        chunk = sock.recv(min(size - len(data), 1 << 20))
        if not chunk:
            raise EOFError("panel connection closed")
        data.extend(chunk)
    return data


def classify(width, height, rgba):
    # Sample near all four edges, inset from the fixture's corner marks.
    grid = (5, 25, 50, 75, 95)
    pixels = []
    for y in grid:
        for x in grid:
            offset = ((height * y // 100) * width + width * x // 100) * 4
            pixels.append(tuple(rgba[offset:offset + 3]))
    for label, color in COLORS.items():
        matches = sum(all(abs(a - b) <= 32 for a, b in zip(rgb, color)) for rgb in pixels)
        if matches == len(pixels):
            return label, matches, pixels[len(pixels) // 2]
    return None, 0, pixels[len(pixels) // 2]


def write_png(path, width, height, rgba):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    stride = width * 4
    encoder = zlib.compressobj(3)
    pixels = bytearray()
    for offset in range(0, len(rgba), stride):
        pixels += encoder.compress(b"\0" + rgba[offset:offset + stride])
    pixels += encoder.flush()
    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) +
                     chunk(b"IDAT", pixels) + chunk(b"IEND", b""))


def capture(port, timeout, first_frame=None, last_frame_path=None):
    started = time.monotonic()
    deadline = started + timeout
    result = {
        "passed": False, "clock": "host monotonic since capture start",
        "frames_received": 0, "controls_received": 0, "observations": [], "cycle": [],
    }
    cycle = result["cycle"]
    last_frame = None
    panel_on = None
    latest_pixels = None
    while time.monotonic() < deadline:
        try:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            with socket.create_connection(("127.0.0.1", port), timeout=min(1, remaining)) as sock:
                sock.sendall(NATIVE_PICTURES)
                while True:
                    tag, width, height, seq = struct.unpack("<4sIII", read_exact(sock, 16, deadline))
                    if tag in (POWER, SENSOR):
                        result["controls_received"] += 1
                        if tag == POWER:
                            panel_on = bool(width)
                            result["panel_on"] = panel_on
                        continue
                    if tag != FRAME or not (1 <= width <= 8192 and 1 <= height <= 8192):
                        result["error"] = f"invalid panel frame header {tag!r}, {width}x{height}"
                        return result
                    rgba = read_exact(sock, width * height * 4, deadline)
                    received = time.monotonic() - started
                    result["frames_received"] += 1
                    if last_frame is not None and not 0 < (seq - last_frame) % (1 << 32) < (1 << 31):
                        result["error"] = f"panel sequence stopped or went backward ({last_frame} to {seq})"
                        return result
                    last_frame = seq
                    if last_frame_path is not None:
                        latest_pixels = (width, height, rgba)
                    if first_frame is not None and result["frames_received"] == 1:
                        write_png(first_frame, width, height, rgba)
                    color, count, center = classify(width, height, rgba)
                    observation = {
                        "seq": seq, "received_s": round(received, 6), "width": width,
                        "height": height, "color": color, "center_rgb": center, "matching_samples": count,
                    }
                    result["observations"].append(observation)
                    if last_frame_path is not None or not color or panel_on is False:
                        continue
                    if cycle and color == cycle[-1]["color"]:
                        continue
                    if color != PATTERN[len(cycle)]:
                        cycle.clear()
                    if color == PATTERN[len(cycle)]:
                        cycle.append(observation)
                    if len(cycle) == len(PATTERN):
                        span = received - cycle[0]["received_s"]
                        if span >= MIN_SPAN and len({(p["width"], p["height"]) for p in cycle}) == 1:
                            result["passed"] = True
                            result["cycle_span_s"] = round(span, 6)
                            return result
                        cycle[:] = [observation]
        except (EOFError, OSError) as error:
            # adb forwarding can accept then close until the native listener starts.
            if result["frames_received"]:
                result["error"] = str(error)
                if last_frame_path is None:
                    return result
                break
            time.sleep(min(0.1, max(0, deadline - time.monotonic())))
    if latest_pixels is not None:
        write_png(last_frame_path, *latest_pixels)
        result["passed"] = True
        return result
    if result["controls_received"] and not result["frames_received"]:
        result["error"] = "panel link connected but no IDFB frames arrived"
    else:
        result["error"] = "panel did not deliver a complete animated fixture during the capture"
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, required=True, help="host port forwarded to the isolated panel link")
    parser.add_argument("--timeout", type=float, default=35, help="capture deadline in seconds")
    parser.add_argument("--report", type=Path, required=True, help="output JSON with frame sequences, receive times and pixels")
    parser.add_argument("--first-frame", type=Path, help="save the first received IDFB frame as PNG")
    parser.add_argument("--observe", type=Path, metavar="LAST_FRAME",
                        help="capture arbitrary app frames and save the last as PNG")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535 or not 0 < args.timeout < float("inf"):
        parser.error("expected a TCP port and a positive finite timeout")
    result = capture(args.port, args.timeout, args.first_frame, args.observe)
    args.report.write_text(json.dumps(result, indent=2) + "\n")
    if not result["passed"]:
        print(f"FAIL native panel: {result['error']} ({result['frames_received']} frames)", file=sys.stderr)
        return 1
    if args.observe:
        print(f"Captured {result['frames_received']} native IDFB frames")
        return 0
    frames = ",".join(str(frame["seq"]) for frame in result["cycle"])
    print(f"PASS native panel: frame sequences {frames}, {result['cycle_span_s']:.3f} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
