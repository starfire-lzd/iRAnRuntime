# SPDX-License-Identifier: GPL-3.0-or-later
"""按定位批次对齐回调和缓存，保留未匹配的读取及授权事件。"""
import argparse
import json
import math
import struct
from pathlib import Path


LAYOUTS = {
    156: struct.Struct("<i10didi3diIiiidB3x"),
    176: struct.Struct("<4xi5d16x5didi3diIiiidB3x"),
}


def decode(hex_record):
    data = bytes.fromhex(hex_record)
    if len(data) not in LAYOUTS:
        raise ValueError(f"未知 clientLocation 长度 {len(data)}")
    values = LAYOUTS[len(data)].unpack(data)
    names = ("horizontalAccuracy altitude verticalAccuracy speed speedAccuracy course "
             "courseAccuracy timestamp confidence lifespan type").split()
    tail = ("rawCourse floor integrity referenceFrame rawReferenceFrame "
            "signalEnvironmentType ellipsoidalAltitude fromSimulationController").split()
    return dict(suitability=values[0], coordinate=list(values[1:3]),
                **dict(zip(names, values[3:14])), rawCoordinate=list(values[14:16]),
                **dict(zip(tail, values[16:])))


def analyze(rows):
    output = []
    batch = None
    callbacks = []
    session = 0
    authorized_since = None
    background = False
    revoked = None
    for row in rows:
        event = row["event"]
        if event == "start":
            session += 1
            background = False
            revoked = None
            callbacks.clear()
        if event in ("start", "authorization"):
            authorized_since = row["time"]
        if event in ("background", "foreground"):
            background = event == "background"
        if row["auth"] in (3, 4):
            revoked = None
        elif row["auth"] == 2 and revoked is None:
            revoked = row["time"]
        warnings = []
        item = dict(row, session=session, background=background, warnings=warnings)
        if revoked is not None:
            item["sinceDenied"] = row["time"] - revoked
        output.append(item)
        if event not in ("callback", "cache", "new"):
            continue
        if batch != row["batch"]:
            callbacks.clear()
            batch = row["batch"]
        fix = row["fix"]
        if fix is None:
            item["match"] = "empty"
            continue
        if revoked is not None:
            item["sampleSinceDenied"] = fix["timestamp"] - revoked
        public = dict(fix)
        record = public.pop("bytes")
        item["fix"] = public
        fields = decode(record) if record else None
        item["fields"] = fields
        if row["auth"] not in (3, 4):
            warnings.append("unauthorized")
        if authorized_since is not None and fix["timestamp"] < authorized_since:
            warnings.append("before-authorization-snapshot")
        if fix["simulated"]:
            warnings.append("simulated")
        if fields is None:
            warnings.append("unknown-layout")
        else:
            item["size"] = len(record) // 2
            for key in ("timestamp", "coordinate", "horizontalAccuracy"):
                if fields[key] != public[key]:
                    warnings.append("public-" + key)
            if row["accuracy"] == 1 and fields["rawCoordinate"] != public["coordinate"]:
                warnings.append("reduced-raw-diff")
        if event == "callback":
            callbacks.append(item)
            continue
        stamp = fix["timestamp"]
        if not callbacks:
            item["match"] = "unmatched"
            continue
        nearest = min(callbacks, key=lambda c: abs(c["fix"]["timestamp"] - stamp))
        delta = stamp - nearest["fix"]["timestamp"]
        item["deltaSeconds"] = delta
        item["match"] = "matched" if abs(delta) < 0.001 else "unmatched"
        item["comparedTimestamp"] = nearest["fix"]["timestamp"]
        item["publicChanges"] = [k for k in public if k != "timestamp"
                                 and public[k] != nearest["fix"][k]]
        other = nearest["fields"]
        item["changes"] = ([k for k in fields if k != "timestamp" and fields[k] != other[k]]
                           if fields and other else None)
    return output


def metres(a, b):
    lat, lon = map(math.radians, a)
    y, x = map(math.radians, b)
    h = math.sin((lat - y) / 2)**2 + math.cos(lat) * math.cos(y) * math.sin((lon - x) / 2)**2
    return 12742000 * math.asin(min(1, math.sqrt(h)))


def precision_pairs(rows):
    # 仅对操作者确认在同一地点静止采集的两组数据使用。
    groups = [[], []]
    for item in rows:
        if item["event"] != "callback" or item["auth"] not in (3, 4):
            continue
        fix = item["fix"]
        if (not fix or fix["simulated"] is not False or fix["accessory"] is not False
                or "before-authorization-snapshot" in item["warnings"]
                or fix["horizontalAccuracy"] < 0
                or abs(item["time"] - fix["timestamp"]) > 15 or not item["fields"]
                or item["fields"]["fromSimulationController"]):
            continue
        groups[item["accuracy"]].append(item)
    full, reduced = groups
    if not full or not reduced:
        raise ValueError("同地点对照需要有效、近期、可解码的精确和模糊授权回调")
    for item in reduced:
        ref = min(full, key=lambda c: abs(c["time"] - item["time"]))
        origin = ref["fix"]["coordinate"]
        yield dict(event="precision", fullTime=ref["time"], reducedTime=item["time"],
                   fullAccuracy=ref["fix"]["horizontalAccuracy"],
                   reducedAccuracy=item["fix"]["horizontalAccuracy"],
                   publicMetres=metres(origin, item["fix"]["coordinate"]),
                   rawMetres=metres(origin, item["fields"]["rawCoordinate"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="+")
    parser.add_argument("--same-site", action="store_true", help="同地点静止精度对照")
    args = parser.parse_args()
    samples = []
    for path in args.logs:
        with path.open() as stream:
            rows = analyze(json.loads(line) for line in stream)
        if not rows:
            parser.error(f"{path} 无事件")
        for row in rows:
            print(json.dumps(dict(row, log=path.name), allow_nan=False))
        if args.same_site:
            samples.extend(rows)
    if args.same_site:
        for pair in precision_pairs(samples):
            print(json.dumps(pair, allow_nan=False))


if __name__ == "__main__":
    main()
