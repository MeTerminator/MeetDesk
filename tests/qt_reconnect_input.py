"""Run python tests/qt_reconnect_input.py <Qt executable> on Windows or Linux.

Linux requires xvfb-run, xauth and libXtst. Neither test targets the user's desktop.
"""

import ctypes as c
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import time


def x11_input(display):
    x = c.CDLL("libX11.so.6")
    xt = c.CDLL("libXtst.so.6")
    x.XOpenDisplay.restype = c.c_void_p
    conn = c.c_void_p(x.XOpenDisplay(display.encode()))
    if not conn.value:
        raise RuntimeError("Cannot open test display")

    def flush(delay=0.15):
        x.XSync(conn, 0)
        time.sleep(delay)

    def focus():
        xt.XTestFakeMotionEvent(conn, 0, 600, 400, 0)
        flush()
        # Xvfb has no window manager. Pointer focus delivers raw keys but
        # does not give Qt's input context an active focus object.
        root, child = c.c_ulong(), c.c_ulong()
        coords = [c.c_int() for _ in range(4)]
        mask = c.c_uint()
        x.XDefaultRootWindow.restype = c.c_ulong
        x.XQueryPointer(conn, c.c_ulong(x.XDefaultRootWindow(conn)), c.byref(root),
                        c.byref(child), *(c.byref(i) for i in coords), c.byref(mask))
        if not child.value:
            raise RuntimeError("No viewer window under the Xvfb pointer")
        x.XSetInputFocus(conn, child, 2, 0)
        flush()

    def key(name, down):
        symbol = ord(name) if len(name) == 1 else {"ctrl": 0xffe3, "backspace": 0xff08}[name]
        code = x.XKeysymToKeycode(conn, symbol)
        assert code
        xt.XTestFakeKeyEvent(conn, code, down, 0)
        flush(0.05 if len(name) == 1 else 0.15)

    def click(button):
        xt.XTestFakeButtonEvent(conn, button, 1, 0)
        xt.XTestFakeButtonEvent(conn, button, 0, 0)
        flush()

    return focus, key, click, lambda: x.XCloseDisplay(conn)


def run_viewer(executable, display, exercise):
    windows = sys.platform == "win32"
    env = dict(os.environ, QT_QPA_PLATFORM="windows" if windows else "xcb", QT_SCALE_FACTOR="1")
    env.pop("MEETDESK_START_MENU", None)
    command = [executable, "--meetdesk-session", "control", "device:input-test"]
    if windows:
        import qt_input_windows
        command = [sys.executable, qt_input_windows.__file__, display, *command]
    else:
        env["DISPLAY"] = display
    with subprocess.Popen(
        command,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env,
    ) as viewer:
        def send(data):
            if not isinstance(data, bytes):
                data = b"J" + json.dumps(data).encode()
            viewer.stdin.write(struct.pack("<I", len(data)) + data)
            viewer.stdin.flush()

        frame = b"V" + struct.pack("<II", 1280, 720) + bytes(1280 * 720 * 4)

        def connect():
            send(dict(event="connection", direct=False, secured=True))
            send(dict(event="geometry", x=0, y=0, width=1280, height=720, scale=1.0))
            send(dict(event="peer", platform="Linux"))
            send(frame)
            time.sleep(0.8)

        if windows:
            focus, key, click, close = qt_input_windows.inputs(int(viewer.stdout.readline()))
        else:
            focus, key, click, close = x11_input(display)
        try:
            exercise(connect, focus, key, click, send, frame)
        finally:
            try:
                close()
            finally:
                viewer.stdin.close()
                try:
                    viewer.wait(timeout=22 if windows else 5)
                except subprocess.TimeoutExpired:
                    viewer.kill()
                    raise
        assert viewer.returncode == 0
        return [json.loads(line) for line in viewer.stdout]


def check(executable, display, during):
    def exercise(connect, focus, key, click, send, frame):
        connect()
        focus()
        # The first key should reach the remote desktop without a click.
        key("backspace", True)
        key("backspace", False)
        click(1)
        if not during:
            key("ctrl", True)
        click(4)
        send(dict(event="grantPending"))
        send(dict(event="message", kind="error", title="Connection Error", text="Timeout"))
        time.sleep(0.3)
        if during:
            key("ctrl", True)
        send(dict(event="grantUpdated"))
        time.sleep(0.2)
        connect()
        click(4)
        click(1)
        key("backspace", True)
        key("backspace", False)
        key("ctrl", False)
        click(5)
        key("ctrl", True)
        click(4)
        key("ctrl", False)

        # A late display acknowledgement can interrupt a live chord.
        # Release it on the old screen. No input is safe until video
        # from the new screen arrives, even with identical dimensions.
        key("ctrl", True)
        click(4)
        send(dict(event="display", index=1))
        send(dict(event="geometry", x=1280, y=0, width=1280, height=720, scale=1.0))
        time.sleep(0.25)
        key("ctrl", False)
        click(1)
        key("backspace", True)
        key("backspace", False)
        click(5)
        send(frame)
        time.sleep(0.35)
        # Scroll without moving the local pointer after switching screens.
        click(5)
        click(1)

    events = run_viewer(executable, display, exercise)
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
        elif action in ("physicalKey", "text"):
            raise AssertionError(f"Unexpected {action} input")
    initial = [(3, False)] if during else [("VK_CONTROL", True), (3, True)]
    assert before == [("VK_BACK", True), ("VK_BACK", False), (9, False), (10, False), *initial], before
    chord = [("VK_CONTROL", True), (3, True), ("VK_CONTROL", False)]
    assert after == [(3, False), *chord, *chord, (3, False), (9, False), (10, False)], after
    presses = [e for e in events if e["action"] == "mouse" and e["mask"] == 9]
    assert presses[1]["x"] == presses[0]["x"] + 1280, presses
    assert presses[1]["y"] == presses[0]["y"], presses
    wheel = max(i for i, e in enumerate(events) if e["action"] == "mouse" and e["mask"] == 3)
    move = next(e for e in reversed(events[:wheel]) if e["action"] == "mouse" and e["mask"] == 0)
    assert (move["x"], move["y"]) == (presses[1]["x"], presses[1]["y"]), (move, presses[1])
    print("Reconnect and monitor switch passed with Ctrl pressed", "during outage" if during else "before outage")


def run(executable, display):
    for during in (False, True):
        check(executable, display, during)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without -O to enable input assertions")
    if sys.platform == "win32":
        import qt_input_windows
        with qt_input_windows.private_desktop() as desktop:
            run(str(Path(sys.argv[1]).resolve()), desktop)
        sys.exit(0)
    # Always create a private display with its own Xauthority cookie.
    os.execvp("xvfb-run", [
        "xvfb-run", "-a", "-s", "-screen 0 1280x800x24 -nolisten tcp",
        sys.executable, "-c",
        "import os, runpy, sys; runpy.run_path(sys.argv[1])['run'](sys.argv[2], os.environ['DISPLAY'])",
        __file__, str(Path(sys.argv[1]).resolve()),
    ])
