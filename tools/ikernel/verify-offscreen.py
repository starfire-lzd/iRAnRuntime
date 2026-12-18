#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify the UIKit fixture's app-owned IOSurface exports."""

import argparse
from pathlib import Path


COLORS = (
    ("red", (220, 50, 47)),
    ("green", (37, 171, 80)),
    ("blue", (40, 109, 224)),
    ("red", (220, 50, 47)),
)


def check_frame(path, target):
    with path.open("rb") as frame:
        if frame.readline() != b"P6\n":
            raise ValueError(f"{path.name}: expected P6")
        width, height = map(int, frame.readline().split())
        if width <= 0 or height <= 0 or frame.readline() != b"255\n":
            raise ValueError(f"{path.name}: invalid image dimensions or depth")
        data = frame.read()
    pixels = width * height
    if len(data) != 3 * pixels:
        raise ValueError(f"{path.name}: expected {pixels} RGB pixels")
    red, green, blue = target
    matching = sum(
        abs(r - red) <= 5 and abs(g - green) <= 5 and abs(b - blue) <= 5
        for r, g, b in zip(data[0::3], data[1::3], data[2::3])
    )
    if matching * 10 < pixels * 9:
        raise ValueError(f"{path.name}: only {matching}/{pixels} pixels match {target}")
    return width, height, matching


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="directory containing UIKitOffscreen-N.ppm")
    args = parser.parse_args()
    try:
        dimensions = None
        for index, (name, rgb) in enumerate(COLORS):
            path = args.directory / f"UIKitOffscreen-{index}.ppm"
            width, height, matching = check_frame(path, rgb)
            if dimensions and dimensions != (width, height):
                raise ValueError(f"{path.name}: changed frame dimensions")
            dimensions = (width, height)
            print(f"offscreen frame {index} {name}: {matching}/{width * height} pixels")
    except (OSError, ValueError) as error:
        parser.exit(1, f"FAIL offscreen IOSurface: {error}\n")
    print("PASS offscreen IOSurface red green blue red pixels")


if __name__ == "__main__":
    main()
