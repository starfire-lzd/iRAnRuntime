#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
: "${ANDROID_SERIAL:?select the Android device}"
panel=${1:?Usage: test-panel-back.sh DEVICE_PANEL_SOCKET_OR_tcp:PORT EXPECT_HANDLED_0_OR_1}
expected=${2:?expected handled result: 0 or 1}
case "$panel" in
    /*) remote="localfilesystem:$panel" ;;
    tcp:*) remote="$panel" ;;
    *)
        [[ $panel =~ ^[0-9]+$ ]] || { echo 'Expected a shell UDS path, tcp:PORT or diagnostic port number.' >&2; exit 2; }
        remote="tcp:$panel" ;;
esac
port=$(adb -s "$ANDROID_SERIAL" forward tcp:0 "$remote")
trap 'adb -s "$ANDROID_SERIAL" forward --remove "tcp:$port" >/dev/null' EXIT
python3 - "$port" "$expected" <<'PY'
import socket
import struct
import sys
import time

expected = int(sys.argv[2])
assert expected in (0, 1)
with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10) as connection:
    connection.sendall(struct.pack("<5I", 0x504E4449, 2, 1, 0, 0))
    connection.sendall(struct.pack("<5I", 0x4B424449, 0, 0, 0, 0))
    stream = connection.makefile("rb")
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        header = stream.read(16)
        if len(header) != 16:
            raise AssertionError("panel disconnected before Back result")
        magic, value, height, _ = struct.unpack("<4I", header)
        if magic == 0x52424449:
            assert value == expected, f"UIKit handled={value}, expected {expected}"
            print(f"PASS: Android Back round trip, handled={value}")
            break
        if magic == 0x42464449:
            remaining = value * height * 4
            while remaining:
                chunk = stream.read(min(remaining, 65536))
                if not chunk:
                    raise AssertionError("panel disconnected during frame")
                remaining -= len(chunk)
        elif magic not in (0x57504449, 0x52534449, 0x46494449):
            raise AssertionError(f"unexpected panel record {magic:#x}")
    else:
        raise AssertionError("guest did not answer Android Back")
PY
