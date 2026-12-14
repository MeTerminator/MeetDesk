"""Exercise the iOS account client against a temporary loopback HTTPS server on macOS."""

import http.server
import json
from pathlib import Path
import ssl
import subprocess
import tempfile
import threading


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        path, code = self.server.responses.pop(0)
        assert self.path == "/test/v1/" + path
        if path == "login":
            assert data == {"username": "fixture", "password": "dummy"}
        if code == 0:
            self.close_connection = True
            return
        self.send_response(code)
        if code == 302:
            self.send_header("Location", "/redirect")
        self.end_headers()
        if code == 200:
            reply = {
                "token": "fixture",
                "deviceId": "sample",
                "transport": {"rendezvous": "", "relay": "", "key": ""},
            }
            self.wfile.write(json.dumps(reply).encode())


def check(directory):
    fixtures = Path(__file__).resolve().parent
    app = fixtures.parent / "App"

    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=directory, check=True, capture_output=True)

    openssl("req", "-new", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "2",
            "-subj", "/CN=MeetDesk Test", "-keyout", "root.key", "-out", "root.pem",
            "-addext", "basicConstraints=critical,CA:TRUE")
    openssl("req", "-new", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=127.0.0.1",
            "-keyout", "leaf.key", "-out", "leaf.csr")
    (directory / "ext.cnf").write_text(
        "subjectAltName=IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n"
    )
    openssl("x509", "-req", "-in", "leaf.csr", "-CA", "root.pem", "-CAkey", "root.key",
            "-CAcreateserial", "-out", "leaf.pem", "-days", "2", "-extfile", "ext.cnf")
    subprocess.run(
        ["swiftc", app / "Account.swift", app / "Login.swift", app / "DevicePresentation.swift", app / "SessionGrants.swift",
         fixtures / "LoginProbe.swift", "-o", "probe"],
        cwd=directory,
        check=True,
    )
    with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
        server.responses = [
            ("login", 0), ("login", 503), ("login", 401), ("login", 200),
            ("pulse", 401), ("login", 302),
        ]
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(directory / "leaf.pem", directory / "leaf.key")
        server.socket = context.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(
                ["./probe", f"https://127.0.0.1:{server.server_port}/test"],
                cwd=directory, timeout=30, check=True,
            )
            assert not server.responses
        finally:
            server.shutdown()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        check(Path(directory))
