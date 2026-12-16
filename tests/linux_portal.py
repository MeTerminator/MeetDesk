"""An unavailable portal must not cause Sunshine to capture the X11 desktop."""

import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time


def check_closed_portal(executable):
    with tempfile.TemporaryDirectory() as directory:
        data = Path(directory)
        (data / "apps.json").write_text('{"env":{},"apps":[{"name":"Desktop"}]}')
        (data / "sunshine.conf").write_text("capture = portal\n")
        host, child = socket.socketpair()
        with host, child, (data / "test.log").open("w+") as log:
            env = dict(os.environ, MEETDESK_SUNSHINE_DATA=directory,
                       MEETDESK_SUNSHINE_SESSION=secrets.token_hex(32),
                       MEETDESK_SUNSHINE_DISPLAY="portal-77",
                       MEETDESK_PORTAL=f"{child.fileno()} 77 1280 720 0 0")
            with subprocess.Popen(
                [executable, f"port={35000 + secrets.randbelow(20000)}", "--meetdesk-display-stream"],
                cwd=executable.parent, env=env, pass_fds=(child.fileno(),),
                stdin=subprocess.PIPE, stdout=log, stderr=log,
            ) as process:
                try:
                    child.close()
                    host.settimeout(10)
                    assert host.recv(1) == b"\x01", "Missing OpenPipeWireRemote request"
                    # The parent closes its socket when the portal denies a new connection.
                    host.close()
                    deadline = time.monotonic() + 15
                    while time.monotonic() < deadline:
                        messages = (data / "test.log").read_text(errors="replace")
                        assert "Found H.264 encoder:" not in messages, "Unexpected capture fallback"
                        if "Video failed to find working encoder" in messages:
                            break
                        assert process.poll() is None, "Sunshine crashed during portal setup"
                        time.sleep(0.05)
                    else:
                        raise AssertionError("Sunshine did not report capture failure")
                    process.stdin.close()
                    assert process.wait(timeout=5) == 0
                except BaseException:
                    process.kill()
                    process.wait()
                    log.seek(0)
                    print(log.read(), file=sys.stderr)
                    raise
    print("Closed portal rejected without falling back to X11.")


if __name__ == "__main__":
    check_closed_portal(Path(sys.argv[1]).resolve())
