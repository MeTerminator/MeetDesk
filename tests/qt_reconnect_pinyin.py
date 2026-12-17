"""Run with a Linux Qt executable, Xvfb, dbus-run-session, ibus and ibus-libpinyin."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from qt_reconnect_input import run_viewer


def exercise(connect, focus, key, click, send, frame):
    def type_keys(text):
        for char in text:
            key(char, True)
            key(char, False)
        time.sleep(0.25)

    connect()
    focus()
    if subprocess.check_output(["ibus", "engine"], text=True).strip() != "libpinyin":
        raise RuntimeError("libpinyin lost focus")
    type_keys("zhong")
    type_keys("guo ")
    type_keys("zhong")
    send(dict(event="grantPending"))
    send(dict(event="message", kind="error", title="Connection Error", text="Timeout"))
    time.sleep(0.4)
    send(dict(event="grantUpdated"))
    time.sleep(0.2)
    connect()
    type_keys("guo ")
    type_keys("nihao ")
    type_keys("zhong")
    send(dict(event="display", index=1))
    send(dict(event="geometry", x=1280, y=0, width=1280, height=720, scale=1.0))
    time.sleep(0.3)
    send(frame)
    time.sleep(0.5)
    type_keys("guo ")
    # Starting a composition while the frozen image is still visible must
    # not queue text for the next display, even with no prior preedit.
    send(dict(event="display", index=0))
    send(dict(event="geometry", x=0, y=0, width=1280, height=720, scale=1.0))
    time.sleep(0.3)
    type_keys("zhong")
    send(frame)
    time.sleep(0.5)
    type_keys("guo ")


def check(executable):
    subprocess.run(["ibus-daemon", "--daemonize", "--panel=disable",
                    "--config=/usr/libexec/ibus-memconf", "--cache=none"], check=True)
    try:
        for _ in range(50):
            address = subprocess.check_output(["ibus", "address"], text=True).strip()
            if address.startswith("unix:"):
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("Private IBus daemon did not start")
        os.environ["IBUS_ADDRESS"] = address
        # The CLI can return before the engine finishes registering.
        subprocess.run(["ibus", "engine", "libpinyin"], check=False)
        for _ in range(50):
            active = subprocess.run(["ibus", "engine"], capture_output=True, text=True)
            if active.stdout.strip() == "libpinyin":
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("libpinyin did not become the active input engine")
        events = run_viewer(executable, os.environ["DISPLAY"], exercise)
    finally:
        subprocess.run(["ibus", "exit"], check=False)
    # An unreset preedit combines zhong + guo into 中国. Raw key fallback
    # would also be wrong, even if the same text were committed afterwards.
    actual = [event for event in events if event["action"] in ("key", "physicalKey", "retry", "text")]
    expected = [{"action": "retry"} if word is None else {"action": "text", "text": word}
                for word in ("中国", None, "国", "你好", "国", "国")]
    if actual != expected:
        raise AssertionError(actual)
    print("IBus Pinyin composition reset on reconnect and monitor switch passed")


if __name__ == "__main__":
    executable = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory() as home:
        config = Path(home, ".config", "MeetDesk")
        config.mkdir(parents=True)
        (config / "MeetDesk.conf").write_text("[session]\ndisableLocalIme=false\n")
        env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=str(config.parent),
                   XDG_CACHE_HOME=home + "/.cache", XDG_RUNTIME_DIR=home,
                   XDG_DATA_HOME=home + "/.local/share", GSETTINGS_BACKEND="memory",
                   QT_IM_MODULE="ibus", NO_AT_BRIDGE="1")
        for name in ("WAYLAND_DISPLAY", "IBUS_ADDRESS", "DBUS_SESSION_BUS_ADDRESS"):
            env.pop(name, None)
        subprocess.run([
            "xvfb-run", "-a", "-s", "-screen 0 1280x800x24 -nolisten tcp",
            "dbus-run-session", "--", sys.executable, "-B", "-c",
            "import qt_reconnect_pinyin as test, sys; test.check(sys.argv[1])",
            executable,
        ], cwd=Path(__file__).parent, env=env, check=True)
