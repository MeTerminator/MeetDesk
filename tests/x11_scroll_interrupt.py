"""Emit controller JSON lines for a dual-Xorg session or check its Qt probe log."""

import argparse
import json
from pathlib import Path


def commands():
    def mouse(mask, x, y):
        return dict(action="mouse", mask=mask, x=x, y=y, mods={})

    for y, interruption in [(110, None), (310, "click"), (510, "key")]:
        yield mouse(0, 1760, y)
        yield mouse(4, 0, 39)
        if interruption == "click":
            yield mouse(9, 1760, y)
            yield mouse(10, 1760, y)
        elif interruption == "key":
            for down in (True, False):
                yield dict(action="key", key="VK_F6", down=down, mods={})
        yield mouse(0, 1760, y + 40)
        yield mouse(4, 0, 1)
        if interruption:
            yield mouse(0, 1760, y + 80)
            yield mouse(4, 0, 39)


def check(path):
    def wheel(y):
        return f"DUMMY1 wheel (1760, {y}) angle (0, 120) pixel (0, 0)"

    expected = [
        wheel(150),
        "DUMMY1 press (1760, 310) angle (0, 0) pixel (0, 0)",
        wheel(390),
        "DUMMY1 F6 down",
        "DUMMY1 F6 up",
        wheel(590),
    ]
    actual = [" ".join(line.split()) for line in path.read_text().splitlines()
              if line.startswith("DUMMY")]
    if actual != expected:
        raise SystemExit(f"Expected {expected!r}, got {actual!r}")
    print("X11 uninterrupted, click and keyboard scroll checks passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path, metavar="PROBE_LOG")
    args = parser.parse_args()
    if args.check:
        check(args.check)
    else:
        for command in commands():
            print(json.dumps(command, separators=(",", ":")))
