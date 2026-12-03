#!/usr/bin/env python3
"""Measure the active MeetDesk video session on an adb-connected Android device."""

import argparse
import bisect
import json
import math
import re
import shlex
import statistics
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial", help="adb device serial")
    parser.add_argument("--seconds", type=int, default=60)
    args = parser.parse_args()
    if args.seconds < 6:
        parser.error("--seconds must be at least 6")
    adb = ["adb"] + (["-s", args.serial] if args.serial else [])

    def shell(*args):
        return subprocess.check_output(adb + ["shell", shlex.join(args)], text=True).strip()

    try:
        pid = shell("pidof", "-s", "com.meetdesk.mobile")
    except subprocess.CalledProcessError:
        parser.exit(1, "Start MeetDesk on the connected Android device before measuring.\n")
    tag = "log.tag.MeetDeskVideo"
    previous = shell("getprop", tag)
    presented = []
    layer = None
    last = 0
    surface_start = None
    surface_end = None
    try:
        shell("setprop", tag, "DEBUG")
        start = float(shell("date", "+%s.%N"))
        deadline = time.monotonic() + args.seconds
        while time.monotonic() < deadline:
            layers = shell("dumpsys", "SurfaceFlinger", "--list")
            candidates = [
                line.split("{")[-1].split(" parentId=")[0].rstrip("}")
                for line in layers.splitlines()
                if "SurfaceView" in line and "com.meetdesk.mobile/" in line and "(BLAST)" in line
                and "Background for" not in line
            ]
            if layer and layer not in candidates:
                raise SystemExit("The video surface changed. Repeat the measurement in one session.")
            if candidates:
                first = layer is None
                layer = candidates[0]
                latency = shell("dumpsys", "SurfaceFlinger", "--latency", layer)
                surface_end = time.monotonic()
                if first:
                    surface_start = surface_end
                times = sorted({
                    int(fields[1]) for line in latency.splitlines()
                    if len(fields := line.split()) == 3 and fields[1].isdigit()
                    and 0 < int(fields[1]) < 2**63 - 1
                })
                if times:
                    if last and times[0] > last:
                        raise SystemExit("SurfaceFlinger history rolled over between samples. Repeat the measurement.")
                    if not first:
                        presented.extend(t for t in times if t > last)
                    last = max(last, times[-1])
            # Some phones expose only 62 completed frames (about 0.5 s at 120 Hz).
            time.sleep(min(0.2, max(0, deadline - time.monotonic())))
        logs = subprocess.check_output(
            adb + ["logcat", "-d", "-v", "epoch", "--pid", pid, "-s", "MeetDeskVideo:D"], text=True
        )
    finally:
        shell("setprop", tag, previous)

    streams = set()
    rates = []
    pattern = (r"^\s*([\d.]+).*?MeetDeskVideo:\s*(.*?) · (\d+\s*×\s*\d+) · "
               r"([\d.]+) FPS · ([\d.]+) Mbps(?: · (\S+) (\S+))?")
    for line in logs.splitlines():
        match = re.search(pattern, line)
        if match and float(match[1]) >= start + 2:
            _, route, size, fps, mbps, backend, codec = match.groups()
            streams.add((route, size.replace(" ", ""), backend, codec))
            rates.append((float(fps), float(mbps)))
    if not rates:
        raise SystemExit("No video statistics. Open a remote desktop or viewing session and retry.")
    if len(streams) != 1:
        raise SystemExit("Route, resolution, streaming backend or codec changed during measurement.")
    route, resolution, backend, codec = streams.pop()
    frame_rates, bitrates = zip(*rates)
    report = {
        "route": route,
        "resolution": resolution,
        "backend": backend,
        "codec": codec,
        "samples": len(rates),
        "median_codec_render_fps": statistics.median(frame_rates),
        "median_video_payload_mbps": statistics.median(bitrates),
    }
    if len(presented) > 1:
        gaps = sorted((b - a) / 1e6 for a, b in zip(presented, presented[1:]))
        seconds = surface_end - surface_start
        # Count across the entire observation window, including stalls at either end.
        # Also expose the worst complete one-second interval within the frame timeline.
        one_second = 1_000_000_000
        starts = range(presented[0], presented[-1] - one_second + 1, one_second)
        counts = [
            bisect.bisect_left(presented, t + one_second) - bisect.bisect_left(presented, t)
            for t in starts
        ]
        report.update(
            surface_frames=len(presented),
            surface_observation_seconds=round(seconds, 2),
            surface_fps=round(len(presented) / seconds, 1),
            surface_min_one_second_fps=min(counts, default=None),
            surface_p95_interval_ms=round(gaps[math.ceil(0.95 * len(gaps)) - 1], 1),
            surface_max_interval_ms=round(gaps[-1], 1),
        )
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
