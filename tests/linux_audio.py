"""Play a test tone on the host or detect it on the viewer's output monitor."""

import argparse
import array
import cmath
import math
import subprocess
import sys


RATE = 48000
FORMAT = ["--raw", f"--rate={RATE}", "--channels=1", "--format=s16le"]


def play(hz):
    pcm = array.array("h", (round(10000 * math.sin(math.tau * hz * i / RATE))
                            for i in range(RATE)))
    if sys.byteorder != "little":
        pcm.byteswap()
    subprocess.run(["paplay", *FORMAT], input=pcm.tobytes() * 3, check=True, timeout=8)


def listen(hz):
    sink = subprocess.check_output(["pactl", "get-default-sink"], text=True).strip()
    with subprocess.Popen(["parec", "-d", sink + ".monitor", *FORMAT],
                          stdout=subprocess.PIPE) as proc:
        try:
            samples = array.array("h", proc.stdout.read(RATE * 2 * 8))
        finally:
            proc.terminate()
    if len(samples) != RATE * 8:
        raise RuntimeError("Incomplete monitor capture")
    if sys.byteorder != "little":
        samples.byteswap()

    def peak(freq):
        size = RATE // 10
        wave = [cmath.exp(-1j * math.tau * freq * i / RATE) for i in range(size)]
        return max(2 * abs(sum(x * y for x, y in zip(samples[i:i + size], wave))) / size
                   for i in range(0, len(samples), size))

    tone, reference = peak(hz), peak(hz + 240)
    print(f"{hz} Hz peak {tone:.1f}, reference {reference:.1f}")
    if tone < 100 or tone < 5 * reference:
        raise SystemExit("Test tone missing or masked by other audio")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("role", choices=["play", "listen"])
    parser.add_argument("hz", type=int, choices=[660, 880])
    args = parser.parse_args()
    (play if args.role == "play" else listen)(args.hz)
