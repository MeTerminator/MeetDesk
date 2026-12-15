"""Check the built Sunshine helper using its MeetDesk process contract."""

import argparse
import http.client
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as xml


def test_sunshine(executable, live_500, display=None):
    base_port = 35000 + secrets.randbelow(20000)
    https_port = base_port - 5
    token = secrets.token_hex(32)
    with tempfile.TemporaryDirectory(prefix="meetdesk-stream-test-") as directory:
        data = Path(directory)
        (data / "apps.json").write_text('{"env":{},"apps":[{"name":"Desktop"}]}')
        environment = dict(os.environ, MEETDESK_SUNSHINE_DATA=directory)
        environment.pop("MEETDESK_SUNSHINE_SESSION", None)
        environment.pop("MEETDESK_LIVE_500_KBPS", None)
        if display is not None:
            environment["MEETDESK_SUNSHINE_DISPLAY"] = display
            environment["MEETDESK_H264_ONLY_444"] = "1"
        if live_500:
            environment["MEETDESK_LIVE_500_KBPS"] = "1"
        args = [executable, f"port={base_port}", "--meetdesk-display-stream"]
        rejected = subprocess.run(args, env=environment, capture_output=True, timeout=5)
        assert rejected.returncode == 1 and b"Launch the stream from MeetDesk." in rejected.stderr, (
            f"Expected MeetDesk launch guard, got exit code {rejected.returncode}"
        )

        with (data / "test.log").open("w+") as log:
            started = time.monotonic()
            with subprocess.Popen(
                args,
                env=dict(environment, MEETDESK_SUNSHINE_SESSION=token),
                cwd=executable.parent,
                stdin=subprocess.PIPE,
                stdout=log,
                stderr=log,
            ) as process:
                try:
                    cert = data / "credentials" / "cacert.pem"
                    deadline = time.monotonic() + 40
                    while time.monotonic() < deadline:
                        if process.poll() is not None:
                            raise AssertionError("Sunshine exited before opening its TLS listener")
                        if cert.is_file():
                            try:
                                with socket.create_connection(("127.0.0.1", https_port), timeout=0.1):
                                    break
                            except OSError:
                                pass
                        time.sleep(0.01)
                    else:
                        raise AssertionError("Sunshine did not open its TLS listener")

                    ready_ms = round((time.monotonic() - started) * 1000)
                    identity = ssl.PEM_cert_to_DER_cert(cert.read_text(encoding="ascii"))
                    context = ssl.create_default_context(cafile=str(cert))
                    context.check_hostname = False

                    def request(path, tokens=()):
                        connection = http.client.HTTPSConnection(
                            "127.0.0.1", https_port, context=context, timeout=3
                        )
                        try:
                            connection.putrequest("GET", path)
                            for value in tokens:
                                connection.putheader("X-MeetDesk-Session", value)
                            connection.endheaders()
                            response = connection.getresponse()
                            return response.status, response.read()
                        finally:
                            connection.close()

                    for endpoint in ("serverinfo", "applist", "launch", "resume", "cancel"):
                        assert request(f"/{endpoint}")[0] == 401, endpoint
                        assert request(f"/{endpoint}", ["0" * 64])[0] == 401, endpoint
                    assert request("/serverinfo", [token, token])[0] == 401
                    assert request("/pair", [token])[0] == 404
                    status, content = request("/applist", [token])
                    assert status == 200 and xml.fromstring(content).findtext("App/AppTitle") == "Desktop"
                    desktop_id = xml.fromstring(content).findtext("App/ID")
                    status, info = request("/serverinfo?uniqueid=test", [token])
                    assert status == 200 and int(desktop_id) > 0
                    assert xml.fromstring(info).findtext("meetdeskDesktopAppId") == desktop_id
                    assert xml.fromstring(info).findtext("meetdeskMinLiveKbps") == ("500" if live_500 else None)
                    # The same TLS connection must carry discovery and the next request.
                    # Authentication is per request, even after successful discovery.
                    connection = http.client.HTTPSConnection(
                        "127.0.0.1", https_port, context=context, timeout=3
                    )
                    try:
                        connection.connect()
                        original = connection.sock
                        assert original.getpeercert(binary_form=True) == identity
                        for path, status in [("/serverinfo", 200), ("/applist", 200), ("/resume", 401)]:
                            headers = {"X-MeetDesk-Session": token} if status == 200 else {}
                            connection.request("GET", path, headers=headers)
                            assert connection.sock is original
                            response = connection.getresponse()
                            assert response.status == status
                            response.read()
                    finally:
                        connection.close()
                    for port in (base_port, base_port + 1):
                        with socket.socket() as client:
                            client.settimeout(0.2)
                            assert client.connect_ex(("127.0.0.1", port)) != 0, port
                    # Profile commands use the existing process's control pipe.
                    # The server should still accept requests after valid and invalid updates.
                    process.stdin.write(
                        b"video 15 500 640 360 0 0\nprofile 15 499\nprofile 24 8000\nprofile 240 500000\n"
                        b"profile 240 500001\nprofile 241 12000\n"
                        b"display 2\nvideo 44 10000 1280 720 0 1\n"
                        b"video 45 10000 8192 720 0 1\nvideo 46 10000 721 720 0 1\n"
                        b"profile 60 12000\n"
                    )
                    process.stdin.flush()
                    # Wait for Sunshine to consume the commands before closing the pipe.
                    changed = "MeetDesk profile requested: 60 FPS, 12000 Kbps"
                    deadline = time.monotonic() + 3
                    while time.monotonic() < deadline:
                        messages = (data / "test.log").read_text(encoding="utf-8", errors="replace")
                        if changed in messages:
                            if display is not None:
                                # /serverinfo advertises H.264 even when capture initialization failed.
                                marker = "Found H.264 encoder: "
                                encoder = next(
                                    (line.split(marker, 1)[1] for line in messages.splitlines() if marker in line),
                                    None,
                                )
                                assert encoder, "No working H.264 encoder on the selected display"
                                print(f"Selected display encoder {encoder}, listener ready in {ready_ms} ms")
                            assert "MeetDesk profile requested: 15 FPS, 500 Kbps" in messages
                            assert "MeetDesk profile requested: 15 FPS, 499 Kbps" not in messages
                            assert "MeetDesk profile requested: 24 FPS, 8000 Kbps" in messages
                            assert "MeetDesk profile requested: 240 FPS, 500000 Kbps" in messages
                            assert "MeetDesk profile requested: 240 FPS, 500001 Kbps" not in messages
                            assert "MeetDesk profile requested: 241 FPS" not in messages
                            assert "MeetDesk profile requested: 44 FPS, 10000 Kbps" in messages
                            assert "MeetDesk profile requested: 45 FPS" not in messages
                            assert "MeetDesk profile requested: 46 FPS" not in messages
                            break
                        assert process.poll() is None, "profile update stopped Sunshine"
                        time.sleep(0.05)
                    else:
                        raise AssertionError("Sunshine did not process the profile update")
                    assert request("/serverinfo?uniqueid=test", [token])[0] == 200
                    process.stdin.close()
                    assert process.wait(timeout=5) == 0, "Sunshine did not shut down cleanly"
                    return identity
                except BaseException:
                    process.kill()
                    process.wait()
                    log.seek(0)
                    print(log.read(), file=sys.stderr)
                    raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--display", help="Require a working encoder on this MeetDesk display")
    args = parser.parse_args()
    if args.display is not None and not args.display.strip():
        parser.error("--display requires a nonempty output name")
    executable = args.executable.resolve()
    first = test_sunshine(executable, False, args.display)
    second = test_sunshine(executable, True, args.display)
    assert first != second, "Sunshine reused a previous stream's TLS identity"
    print("Managed Sunshine authorization, profile updates and shutdown checks passed.")
