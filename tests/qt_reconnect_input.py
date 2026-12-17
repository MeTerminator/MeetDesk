"""Run python3 tests/qt_reconnect_input.py <Linux Qt executable> with Xvfb and libXtst."""

import ctypes as c
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import time


def check(executable, display):
    x = c.CDLL("libX11.so.6")
    xt = c.CDLL("libXtst.so.6")
    x.XOpenDisplay.restype = c.c_void_p
    conn = c.c_void_p(x.XOpenDisplay(display.encode()))
    if not conn.value:
        raise RuntimeError("Cannot open test display")

    def flush():
        x.XSync(conn, 0)
        time.sleep(0.15)

    def key(symbol, down):
        code = x.XKeysymToKeycode(conn, symbol)
        assert code
        xt.XTestFakeKeyEvent(conn, code, down, 0)
        flush()

    def click(button):
        xt.XTestFakeButtonEvent(conn, button, 1, 0)
        xt.XTestFakeButtonEvent(conn, button, 0, 0)
        flush()

    env = dict(os.environ, DISPLAY=display, QT_QPA_PLATFORM="xcb", QT_SCALE_FACTOR="1")
    env.pop("MEETDESK_START_MENU", None)
    with subprocess.Popen(
        [executable, "--meetdesk-session", "control", "device:input-test"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env,
    ) as viewer:
        def send(data):
            if not isinstance(data, bytes):
                data = b"J" + json.dumps(data).encode()
            viewer.stdin.write(struct.pack("<I", len(data)) + data)
            viewer.stdin.flush()

        def connect():
            send(dict(event="connection", direct=False, secured=True))
            send(dict(event="geometry", x=0, y=0, width=1280, height=720, scale=1.0))
            send(dict(event="peer", platform="Linux"))
            send(b"V" + struct.pack("<II", 1280, 720) + bytes(1280 * 720 * 4))
            time.sleep(0.8)

        ctrl, backspace = 0xffe3, 0xff08
        try:
            connect()
            xt.XTestFakeMotionEvent(conn, 0, 600, 400, 0)
            flush()
            click(1)
            key(ctrl, True)
            click(4)
            send(dict(event="grantPending"))
            send(dict(event="message", kind="error", title="Connection Error", text="Timeout"))
            time.sleep(0.3)
            send(dict(event="grantUpdated"))
            time.sleep(0.2)
            connect()
            click(4)
            click(1)
            key(backspace, True)
            key(backspace, False)
            key(ctrl, False)
            click(5)
            key(ctrl, True)
            click(4)
            key(ctrl, False)
        finally:
            x.XCloseDisplay(conn)
            viewer.stdin.close()
            try:
                viewer.wait(timeout=5)
            except subprocess.TimeoutExpired:
                viewer.kill()
                raise
        assert viewer.returncode == 0
        events = [json.loads(line) for line in viewer.stdout]

    before, after = [], []
    target = before
    for event in events:
        action = event["action"]
        if action == "retry":
            assert target is before
            target = after
        elif action == "mouse" and event["mask"]:
            target.append((event["mask"], event["mods"]["ctrl"]))
        elif action == "key":
            target.append((event["key"], event["down"]))
    assert before == [(9, False), (10, False), ("VK_CONTROL", True), (3, True)], before
    assert after == [(3, False), ("VK_CONTROL", True), (3, True), ("VK_CONTROL", False)], after
    print("Held Ctrl did not cross the reconnect boundary")


if __name__ == "__main__":
    # Always create a private display with its own Xauthority cookie.
    os.execvp("xvfb-run", [
        "xvfb-run", "-a", "-s", "-screen 0 1280x800x24 -nolisten tcp",
        sys.executable, "-c",
        "import os, runpy, sys; runpy.run_path(sys.argv[1])['check'](sys.argv[2], os.environ['DISPLAY'])",
        __file__, str(Path(sys.argv[1]).resolve()),
    ])
