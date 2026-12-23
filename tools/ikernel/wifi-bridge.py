#!/usr/bin/env python3
"""Test-host network report bridge (IDWN) for the ikernel host link."""
import ipaddress
import argparse, re, socket, struct, subprocess, time

REPORT = struct.Struct("<IIIiIIIIII32s6sBBII")
COMMAND = struct.Struct("<IIIIBB6sB3s32s64s")
SCAN_HEADER = struct.Struct("<III")
SCAN_ENTRY = struct.Struct("<IiHBB32s6sH512s")
DISCOVERY_MAGIC = 0x44574449
DISCOVERY_HEADER = struct.Struct("<III")
DISCOVERY_ENTRY = struct.Struct("<128s64s48sIHH")


def unpack_command(raw):
    """Decode an IDWC control command sent by ikernel to the Android host bridge."""
    magic, seq, op, arg, ssid_len, security, bssid, pass_len, _pad, ssid, passphrase = COMMAND.unpack(raw)
    if magic != 0x43574449:
        raise ValueError("bad IDWC magic")
    return {
        "seq": seq, "op": op, "arg": arg,
        "ssid": ssid[:min(ssid_len, 32)].decode("utf-8", errors="replace"),
        "security": security,
        "bssid": bssid,
        "passphrase_len": pass_len,
        "passphrase": passphrase[:min(pass_len, 64)].decode("utf-8", errors="replace"),
    }


def adb(serial, *args):
    cmd = ["adb"]
    if serial:
        cmd += ["-s", serial]
    return subprocess.run(cmd + list(args), capture_output=True, text=True).stdout


def parse_wifi_status(text):
    """Parse `cmd wifi status` output into the IDWF report fields."""
    powered = "Wifi is enabled" in text
    ssid_m = re.search(r'Wifi is connected to "(.+?)"', text)
    if not ssid_m and "WifiInfo: SSID:" in text:
        ssid_m = re.search(r'WifiInfo: SSID: "(.+?)"', text)
    if not powered or not ssid_m:
        return powered, 0, b"", b"", 0, 0, 0, 3
    ssid = ssid_m.group(1).encode("utf-8")[:32]
    bssid_m = re.search(r"BSSID: ([0-9a-fA-F:]{17})", text)
    bssid = bytes(int(x, 16) for x in bssid_m.group(1).split(":")) if bssid_m else b"\0" * 6
    rssi_m = re.search(r"RSSI: (-?\d+)", text)
    freq_m = re.search(r"Frequency: (\d+)MHz", text)
    speed_m = re.search(r"Link speed: (\d+)Mbps", text)
    sec_m = re.search(r"Security type: (\d+)", text)
    rssi = int(rssi_m.group(1)) if rssi_m else 0
    freq = int(freq_m.group(1)) if freq_m else 0
    speed = int(speed_m.group(1)) if speed_m else 0
    sec = int(sec_m.group(1)) if sec_m else 0
    security = {0: 1, 1: 2, 2: 3, 3: 5, 4: 4, 5: 5, 9: 5}.get(sec, 0)
    return powered, 1, ssid, bssid, rssi, freq, speed, security


def interface_report(text):
    powered, assoc, ssid, bssid, rssi, freq, speed, security = parse_wifi_status(text)
    ip = mask = gateway = 0
    flags = 2
    match = re.search(r"(?m)^(\d+): (\S+) +inet ([0-9./]+)", text)
    if match and assoc:
        index, name, cidr = match.groups()
        address = ipaddress.IPv4Interface(cidr)
        ip = int.from_bytes(address.ip.packed, "little")
        mask = int.from_bytes(address.netmask.packed, "little")
        flags |= int(index) << 8
        if re.search(r"(?m)^192\.0\.2\.1 .*?dev " + re.escape(name) + r"\b", text):
            flags |= 4
        route = re.search(r"(?m)^default via ([0-9.]+) dev " + re.escape(name) + r"\b", text)
        if route:
            gateway = int.from_bytes(socket.inet_aton(route.group(1)), "little")
    primary = (ip, mask, gateway, (flags & ~255) | 7) if flags & 4 else (0, 0, 0, 0)
    return (REPORT.pack(0x4e574449, powered, assoc, rssi, freq, speed, ip, mask, gateway,
                        len(ssid), ssid, bssid, security, 0, flags, 0)
            + struct.pack("<4I", *primary))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--serial", default="")
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--cycle", action="store_true", help="withdraw and restore the guest link without modifying Android Wi-Fi")
    ap.add_argument("--interval", type=float, default=2.0)
    ap.add_argument("--seconds", type=float, default=0)
    args = ap.parse_args()
    adb(args.serial, "forward", f"tcp:{args.port}", f"tcp:{args.port}")
    deadline = time.monotonic() + args.seconds if args.seconds else None
    sock = None
    started = None
    try:
        while deadline is None or time.monotonic() < deadline:
            if sock is None:
                try:
                    sock = socket.create_connection(("127.0.0.1", args.port), timeout=2)
                except OSError:
                    time.sleep(0.5)
                    continue
            status = adb(args.serial, "shell", "cmd wifi status; ip -o -4 addr show wlan0; "
                         "ip -4 route get 192.0.2.1; ip -4 route show table all")
            try:
                if started is None:
                    started = time.monotonic()
                if args.cycle and 6 <= time.monotonic() - started < 13:
                    status = "Wifi is enabled"
                sock.sendall(interface_report(status))
            except OSError:
                try:
                    sock.close()
                except OSError:
                    pass
                sock = None
            time.sleep(args.interval)
    finally:
        if sock is not None:
            sock.close()
        adb(args.serial, "forward", "--remove", f"tcp:{args.port}")


if __name__ == "__main__":
    main()
