"""Exercise dashboard lifecycle in an isolated Xvfb session (python3-xlib)."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from Xlib import X, display, protocol


def wait_for(check, message):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(0.05)
    raise AssertionError(message)


def check_dashboard(executable):
    x = display.Display()
    root = x.screen().root
    tray = x.intern_atom("_NET_SYSTEM_TRAY_S0")
    assert not x.get_selection_owner(tray), "Run in an isolated Xvfb display"

    def dashboard():
        return next((w for w in root.query_tree().children
                     if w.get_attributes().map_state == X.IsViewable
                     and w.get_wm_name() == "MeetDesk"), None)

    def close(window):
        window.send_event(protocol.event.ClientMessage(
            window=window, client_type=x.intern_atom("WM_PROTOCOLS"),
            data=(32, [x.intern_atom("WM_DELETE_WINDOW"), X.CurrentTime, 0, 0, 0])))
        x.flush()

    for with_tray in (False, True):
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=directory,
                       XDG_CONFIG_HOME=directory, XDG_DATA_HOME=directory,
                       QT_QPA_PLATFORM="xcb", XDG_SESSION_TYPE="x11")
            env.pop("WAYLAND_DISPLAY", None)
            if with_tray:
                owner = root.create_window(0, 0, 1, 1, 0, X.CopyFromParent)
                owner.set_selection_owner(tray, X.CurrentTime)
                x.sync()
            args = [executable] if with_tray else [executable, "--background"]
            with subprocess.Popen(args, env=env) as process:
                try:
                    window = wait_for(dashboard, "Dashboard never became visible")
                    children = Path(f"/proc/{process.pid}/task/{process.pid}/children")
                    core = wait_for(lambda: next((pid for pid in children.read_text().split()
                                    if Path(f"/proc/{pid}/comm").read_text().strip() == "meetdesk-core"),
                                    None), "Account core did not start")
                    if with_tray:
                        close(window)
                        wait_for(lambda: not dashboard(), "Dashboard did not hide")
                        subprocess.run([executable], env=env, timeout=5, check=True)
                        assert wait_for(dashboard, "Dashboard did not reopen").id == window.id
                        assert core in children.read_text().split()
                        owner.destroy()
                        x.sync()
                    close(window)
                    assert process.wait(timeout=8) == 0
                    assert not Path(f"/proc/{core}").exists(), "Orphan account core"
                finally:
                    if process.poll() is None:
                        process.kill()
    x.close()
    print("Dashboard visibility, tray close, reactivation and core shutdown passed.")


if __name__ == "__main__":
    check_dashboard(Path(sys.argv[1]).resolve())
