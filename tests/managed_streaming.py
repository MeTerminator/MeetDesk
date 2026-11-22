"""Check the built Sunshine helper using its MeetDesk process contract."""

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


def test_sunshine(executable):
    base_port = 35000 + secrets.randbelow(20000)
    https_port = base_port - 5
    token = secrets.token_hex(32)
    with tempfile.TemporaryDirectory(prefix="meetdesk-stream-test-") as directory:
        data = Path(directory)
        (data / "apps.json").write_text('{"env":{},"apps":[{"name":"Desktop"}]}')
        environment = dict(os.environ, MEETDESK_SUNSHINE_DATA=directory)
        environment.pop("MEETDESK_SUNSHINE_SESSION", None)
        args = [executable, f"port={base_port}", "--meetdesk-display-stream"]
        rejected = subprocess.run(args, env=environment, capture_output=True, timeout=5)
        assert rejected.returncode != 0, "Sunshine started without a session credential"

        with (data / "test.log").open("w+") as log:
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
                        time.sleep(0.1)
                    else:
                        raise AssertionError("Sunshine did not open its TLS listener")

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
                    assert request("/serverinfo?uniqueid=test", [token])[0] == 200
                    for port in (base_port, base_port + 1):
                        with socket.socket() as client:
                            client.settimeout(0.2)
                            assert client.connect_ex(("127.0.0.1", port)) != 0, port
                    process.stdin.close()
                    assert process.wait(timeout=5) == 0, "Sunshine did not shut down cleanly"
                except BaseException:
                    process.kill()
                    process.wait()
                    log.seek(0)
                    print(log.read(), file=sys.stderr)
                    raise


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 tests/managed_streaming.py /path/to/Sunshine")
    test_sunshine(Path(sys.argv[1]).resolve())
    print("Managed Sunshine authorization and shutdown checks passed.")
