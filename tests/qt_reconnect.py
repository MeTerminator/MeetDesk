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
                action = json.loads(line).get("action")
                if action in ("retry", "debugPaint"):
                    actions.put(action)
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
            sample = dict(event="quality", kernel="moonlight", stream="60.0 8.8 20 0 2 1 0 265")
            send(peer, frame, sample, "grantPending", frame, "grantResumed")
            expect("debugPaint", 3)
            # Even an already scheduled retry must wait for a fresh credential.
            # A queued sample and frame cannot restart reporting on a dead stream.
            send(error, "grantPending", frame, sample, dict(error, text="MeetDesk session authorization expired"))
            expect(None, 2.2)
            send("grantUpdated")
            expect("retry", 3)
            # A frame queued just before the next peer belongs to the dead stream.
            # Keep the batch small enough to fit in one pipe write.
            late = b"V" + struct.pack("<II", 2, 2) + bytes(16)
            send(late, peer, sample)
            expect(None, 2.2)
            # An acknowledgement can share the GUI wakeup with a frame
            # from the previous monitor. Wait for a frame after the switch.
            send(dict(event="display", index=0), late, dict(event="display", index=1), sample)
            expect(None, 2.2)
            # A duplicate acknowledgement must not discard the only new frame.
            send(late, dict(event="display", index=1), sample)
            expect("debugPaint", 3)
            send(frame, "grantPending", error, "grantResumed")
            expect("retry", 3)
            # Duplicate errors share a timer. Only live video resets backoff.
            send(peer, frame, error, error, frame)
            expect(None, 0.6)
            expect("retry", 2)
            send(peer, "grantPending", "grantResumed", error)
            expect(None, 1.5)
            expect("retry", 2)
            # The host's short grant cache can expire before the broker notices
            # lost presence. Do not end the viewer on this early login error.
            missing = dict(error, title="Login Error", text="MeetDesk account authorization is required")
            send(peer, frame, missing, "grantPending")
            expect(None, 1.3)
            send("grantUpdated")
            expect("retry", 3)
            # A brief loss can also heal without the controller losing its lease.
            send(peer, frame, dict(error, text="MeetDesk session authorization expired"))
            expect("retry", 4)
            # Other login rejections remain terminal.
            send(peer, frame, dict(missing, text="Access denied"), "grantUpdated")
            expect(None, 1.3)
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
