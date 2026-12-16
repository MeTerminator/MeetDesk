"""Check the Qt viewer's input coordinates under a private Xvfb with python-xlib."""

import json
import os
import select
import struct
import subprocess
import sys
import tempfile
import time

from Xlib import X, display
from Xlib.ext import xtest


def packet(ui, payload):
    ui.stdin.write(struct.pack("<I", len(payload)) + payload)
    ui.stdin.flush()


def event(ui, name, **values):
    packet(ui, b"J" + json.dumps(dict(event=name, **values)).encode())


def canvas(screen, color):
    w, h = screen.width_in_pixels, screen.height_in_pixels
    for _ in range(50):
        time.sleep(.08)
        pixels = screen.root.get_image(0, 0, w, h, X.ZPixmap, 0xffffffff).data
        first = pixels.find(color * 16)
        last = pixels.rfind(color * 16)
        if first >= 0:
            top, left = divmod(first // 4, w)
            bottom, right = divmod(last // 4 + 15, w)
            return left, top, right, bottom
    raise TimeoutError("Viewer did not display the test frame")


def click(dpy, ui, x, y):
    xtest.fake_input(dpy, X.MotionNotify, x=x, y=y)
    xtest.fake_input(dpy, X.ButtonPress, 1)
    xtest.fake_input(dpy, X.ButtonRelease, 1)
    dpy.sync()
    while select.select([ui.stdout], [], [], 2)[0]:
        line = ui.stdout.readline()
        if not line:
            break
        command = json.loads(line)
        if command.get("action") == "mouse" and command["mask"] == 9:
            return command["x"], command["y"]
    raise TimeoutError(f"Missing click at {(x, y)}")


def exercise(dpy, ui):
    event(ui, "peer", platform="Linux", hostname="Linux")
    displays = [
        dict(x=0, y=0, width=1280, height=800, scale=1.0),
        dict(x=1280, y=0, width=1600, height=900, scale=1.25),
        dict(x=-960, y=-120, width=1920, height=1080, scale=2.0),
    ]
    event(ui, "displays", items=displays)
    for index, geometry in enumerate(displays):
        event(ui, "display", index=index)
        event(ui, "geometry", **geometry)
        w, h = geometry["width"], geometry["height"]
        color = bytes([34, 75 + index, 121, 255])
        packet(ui, b"V" + struct.pack("<II", w, h) + color * (w * h))
        left, top, right, bottom = canvas(dpy.screen(), color)
        for fraction in (.08, .5, .92):
            point = (round(left + (right - left) * fraction),
                     round(top + (bottom - top) * fraction))
            actual = click(dpy, ui, *point)
            expected = tuple(round(geometry[axis] + (size / geometry["scale"] - 1) * fraction)
                             for axis, size in zip(("x", "y"), (w, h)))
            if max(abs(a - b) for a, b in zip(actual, expected)) > 4:
                raise AssertionError((geometry, point, actual, expected))
        print(f"Display {index} at {geometry['scale']:.0%} passed")


if __name__ == "__main__":
    if sys.argv[2:] != ["--xvfb"]:
        os.execvp("xvfb-run", ["xvfb-run", "-a", "-s", "-screen 0 1920x1200x24 -nolisten tcp",
                              "dbus-run-session", "--", sys.executable, __file__, sys.argv[1], "--xvfb"])
    with tempfile.TemporaryDirectory() as home:
        env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=home, XDG_RUNTIME_DIR=home,
                   QT_QPA_PLATFORM="xcb", XDG_SESSION_TYPE="x11")
        with subprocess.Popen([sys.argv[1], "--meetdesk-session", "control", "device:Test"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              bufsize=0, env=env) as viewer:
            try:
                exercise(display.Display(), viewer)
            finally:
                viewer.terminate()
