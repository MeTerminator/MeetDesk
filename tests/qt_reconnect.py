"""Exercise the real Qt viewer over its native binary pipe without a broker.

Run python tests/qt_reconnect.py <MeetDesk executable> with Qt's offscreen
platform plugin available. No account, network or remote desktop is required.
"""

import json
import os
from pathlib import Path
from queue import Empty, Queue
import struct
import subprocess
import sys
from threading import Thread


def check(executable, mode):
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    env.pop("MEETDESK_START_MENU", None)
    with subprocess.Popen(
        [executable, "--meetdesk-session", mode, "device:reconnect-test"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env,
    ) as viewer:
        actions = Queue()

        def read():
            for line in viewer.stdout:
                if json.loads(line).get("action") == "retry":
                    actions.put("retry")
            actions.put("exit")

        def send(*events):
            for event in events:
                if isinstance(event, str):
                    event = {"event": event}
                data = event if isinstance(event, bytes) else b"J" + json.dumps(event).encode()
                viewer.stdin.write(struct.pack("<I", len(data)) + data)
            viewer.stdin.flush()

        def expect(expected, timeout):
            try:
                actual = actions.get(timeout=timeout)
            except Empty:
                actual = None
            if actual != expected:
                raise AssertionError(f"{mode}: expected {expected}, got {actual}")

        Thread(target=read, daemon=True).start()
        peer = dict(event="peer", platform="Linux")
        frame = b"V" + struct.pack("<II", 640, 360) + bytes(640 * 360 * 4)
        error = dict(event="message", kind="error", title="Connection Error", text="Timeout")
        try:
            # A broker outage alone must not restart a working data channel.
            send(peer, frame, "grantPending", frame, "grantResumed")
            expect(None, 1.3)
            # Even an already scheduled retry must wait for a fresh credential.
            send(error, "grantPending", frame, dict(error, text="MeetDesk session authorization expired"))
            expect(None, 1.3)
            send("grantUpdated")
            expect("retry", 3)
            send(peer, frame, "grantPending", error, "grantResumed")
            expect("retry", 3)
            # Duplicate errors share a timer. Backoff resets on the next peer.
            send(peer, frame, error, error, frame)
            expect(None, 0.6)
            expect("retry", 2)
            send(error)
            expect(None, 1.5)
            expect("retry", 2)
            # A late grant must not undo an explicit peer disconnect.
            send(peer, frame, "grantPending", dict(error, text="Closed manually by the peer"), "grantUpdated")
            expect(None, 1.3)
        finally:
            viewer.stdin.close()
            try:
                viewer.wait(timeout=5)
            except subprocess.TimeoutExpired:
                viewer.kill()
                raise
        if viewer.returncode:
            raise RuntimeError(f"{mode} viewer exited with {viewer.returncode}")
        print(f"{mode} reconnect checks passed")


if __name__ == "__main__":
    for mode in ("control", "view"):
        check(Path(sys.argv[1]).resolve(), mode)
