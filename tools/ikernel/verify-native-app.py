#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Assess the strict native UIKit baseline from one archived test-backboard run."""

import argparse
import json
import math
import re
import runpy
from pathlib import Path

PANEL = runpy.run_path(str(Path(__file__).with_name("verify-panel.py")))
PATTERN = PANEL["PATTERN"]
MIN_SPAN = PANEL["MIN_SPAN"]
PROCESSES = {
    "BackBoard": "/usr/libexec/backboardd",
    "scene host": "/usr/local/bin/runtime-scene-host",
    "RuntimeBoard XPC": "/usr/local/bin/runtime-board-xpc",
}
SPAWN = re.compile(r"^\s*posix_spawn (\S+) -> pid (\d+) \(host \d+, task \d+\)", re.M)
SCENE = "dev.iosruntime.ikernel.uikit.scene"


def panel_cycle(report):
    """Check the verifier's selected cycle against its raw observations."""
    if not isinstance(report, dict) or report.get("passed") is not True or report.get("panel_on") is not True:
        return False
    cycle, frames = report.get("cycle"), report.get("observations")
    if (not isinstance(cycle, list) or len(cycle) != len(PATTERN)
            or not isinstance(frames, list) or report.get("frames_received") != len(frames)):
        return False

    remaining = iter(frames)
    sequences = []
    timestamps = []
    for color, frame in zip(PATTERN, cycle):
        if not isinstance(frame, dict) or frame.get("color") != color or frame not in remaining:
            return False
        counts, rgb = frame.get("matching_samples"), frame.get("center_rgb")
        width, height, seq = (frame.get(key) for key in ("width", "height", "seq"))
        time = frame.get("received_s")
        if (type(counts) is not int or counts != 25
                or not isinstance(rgb, list) or len(rgb) != 3
                or any(type(v) is not int or not 0 <= v <= 255 for v in rgb)
                or width != 1170 or height != 2532
                or type(seq) is not int or not 0 <= seq < (1 << 32)
                or type(time) not in (int, float) or not math.isfinite(time) or time < 0):
            return False
        sequences.append(seq)
        timestamps.append(time)
    return (all(0 < (b - a) % (1 << 32) < (1 << 31) for a, b in zip(sequences, sequences[1:]))
            and all(a < b for a, b in zip(timestamps, timestamps[1:]))
            and timestamps[-1] - timestamps[0] >= MIN_SPAN - 0.000001)


def inspect(run):
    failures = []

    def read(name):
        try:
            return (run / name).read_text(errors="replace")
        except OSError:
            failures.append(f"missing or unreadable {name}")
            return ""

    def read_json(name):
        content = read(name)
        if not content:
            return {}
        try:
            data = json.loads(content)
            if isinstance(data, dict):
                return data
        except ValueError:
            pass
        failures.append(f"invalid {name}")
        return {}

    launch = read_json("launch.json")
    app_path = launch.get("app")
    spawned = SPAWN.findall(read("guest-processes.log"))
    pids = {}
    expected = PROCESSES | {"UIKit IPA": app_path}
    for name, path in expected.items():
        matches = {int(pid) for exe, pid in spawned if exe == path and int(pid) > 1}
        if len(matches) == 1:
            pids[name] = next(iter(matches))
        else:
            failures.append(f"expected one {name} PID at {path}")
    if len(set(pids.values())) != len(pids):
        failures.append("native processes do not have distinct guest PIDs")
    if (launch.get("bundle_id") != SCENE or not isinstance(app_path, str)
            or not app_path.endswith("/UIKitProbe.app/UIKitProbe")):
        failures.append("launch metadata does not identify the external UIKit scene fixture")

    host = read("scene-host.log")
    app = read("UIKitProbe.log")
    guest = read("guest.log")
    provider = pids.get("RuntimeBoard XPC")
    for name in ("BackBoard", "scene host", "UIKit IPA"):
        line = (f"[pid {provider} fd 2] RuntimeBoardXPC pid={pids.get(name)} "
                "op=handshakeWithRequest: result=0 type=RBSHandshakeResponse")
        if line not in guest:
            failures.append(f"missing RuntimeBoard handshake for {name}")
    forbidden = {"runningboardd", "SpringBoard", "runtime-render", "RuntimeRender", "runtime-display", "RuntimeDisplay"}
    modes = ("UIKitProbe live bridge", "UIKitProbe offscreen", "UIKitProbe PASS live bridge",
             "UIKitProbe PASS offscreen", "UIKitProbe runtime scene:")
    if (any(Path(exe).name in forbidden for exe, _ in spawned)
            or any(marker in app for marker in modes)
            or "RuntimeSceneHost display marker" in host
            or any((run / name).exists() for name in ("live-activity.log", "live-screen.png", "offscreen-pixels.log"))
            or any(run.glob("UIKitOffscreen-*.ppm"))):
        failures.append("runningboardd, alternate renderer, local scene, SpringBoard, or display bridge evidence present")

    app_pid = pids.get("UIKit IPA")
    reservation = re.search(rf"^RuntimeSceneHost RuntimeBoard foreground pid={app_pid} generation=([1-9]\d*) state=2$", host, re.M)
    if not reservation:
        failures.append("no RuntimeBoard foreground reservation for the app")
    elif (f"UIKitProbe RuntimeBoard foreground pid={app_pid} generation={reservation[1]} "
          f"host={pids.get('scene host')}") not in app.splitlines():
        failures.append("app and scene host disagree on the RuntimeBoard foreground instance")
    reports = re.findall(r"^UIKitProbe external scene window context id=(\d+) display=\d+ commit=[1-9]\d*$", app, re.M)
    accepted = set(re.findall(r"^UIKitProbe external scene host accepted context id=(\d+)$", app, re.M))
    attached = set(re.findall(
        rf"^RuntimeSceneHost native attach pid={app_pid} child=([1-9]\d*) child-commit=[1-9]\d* "
        r"parent=[1-9]\d* parent-commit=[1-9]\d* acknowledged=1 rendered=[01]$", host, re.M))
    delegate = f"RuntimeSceneHost native workspace delegate pid={app_pid} workspace={SCENE} main=1"
    activation = (f"RuntimeSceneHost native activation requested pid={app_pid} "
                  f"generation={reservation[1]} scene={SCENE}.main") if reservation else None
    host_lines = host.splitlines()
    if delegate not in host_lines and activation not in host_lines:
        failures.append("no native workspace callback or host activation request for the fixture instance")
    if not (set(reports) & accepted & attached):
        failures.append("no matching application CAContext reported, attached and acknowledged")
    if not all(marker in app for marker in (
        "UIKitProbe scene connected class=UIWindowScene", "UIKitProbe scene active state=0",
        "UIKitProbe window visible key=1 hidden=0",
        "UIKitProbe PASS native window and red green blue red draw sequence",
    )):
        failures.append("no active visible UIKit window and RGBR drawing success")

    port = re.fullmatch(r"device=([1-9]\d*) host=[1-9]\d*", read("panel-ports").strip())
    if not port or not re.search(rf"^ikernel: panel link on 127\.0\.0\.1:{port[1]}$", guest, re.M):
        failures.append("no matching native IDFB listener in the guest trace")
    swaps = len(re.findall(r"^\s*SwapEnd state:", guest, re.M))
    if swaps < len(PATTERN):
        failures.append(f"only {swaps} native SwapEnd records; four application states are required")
    panel = read_json("native-panel.json")
    if not panel_cycle(panel):
        failures.append(f"no verified native IDFB RGBR cycle ({panel.get('frames_received', 0)} frames)")
    if read("status").strip() != "0":
        failures.append("guest did not exit successfully")
    return {
        "passed": not failures, "processes": pids, "swap_end_count": swaps,
        "idfb_frames": panel.get("frames_received", 0), "missing": failures,
        "restart": "not verified: requires exit and relaunch of the IPA in the same session",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="archived test-backboard output directory")
    args = parser.parse_args()
    result = inspect(args.directory)
    print(json.dumps(result, indent=2))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
