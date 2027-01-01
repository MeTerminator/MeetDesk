#!/usr/bin/env python3
"""Run with hbbs, hbbr, meetdesk-server, meetdesk-headless and meetdesk-native
on PATH on an isolated Linux, macOS, or Windows host. Set MEETDESK_TEST_RELAY_IP
to a non-loopback local IPv4 address if the hostname resolves to loopback.
"""
import base64
import contextlib
import ipaddress
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request


PLATFORM = {"linux": "linux", "darwin": "macos", "win32": "windows"}[sys.platform]
WINDOWS = PLATFORM == "windows"


def command(action, **params):
    print(json.dumps(dict(action=action, **params)), flush=True)


def frontend(mode):
    # Act as the controller's Qt pipe peer. Both native engines are real.
    output = b""
    while True:
        size = int.from_bytes(sys.stdin.buffer.read(4), "little")
        assert 0 < size < 2**24
        event = json.loads(sys.stdin.buffer.read(size)[1:])
        kind = event["event"]
        if kind in ("message", "terminalError", "job"):
            print(mode, str(event)[:180], file=sys.stderr)
        if mode == "terminal":
            if kind == "peer":
                command("terminalOpen", id=1)
            if kind == "terminalOpened":
                assert event["success"]
                expr = "12345+23456\r" if WINDOWS else "echo $((12345+23456))\n"
                command("terminalInput", id=1, data=expr)
            if kind == "terminalData":
                output += base64.b64decode(event["data"])
                if b"35801" in output:
                    break
        if mode == "files":
            if kind == "peer":
                command("transfer", remote=False, id=1, path=str(Path("source").resolve()),
                        to=str(Path("received").resolve()))
            if kind == "job" and event["state"] == "done":
                if event["id"] == 2:
                    break
                command("transfer", remote=True, id=2, path=str(Path("received").resolve()),
                        to=str(Path("download").resolve()))
        if mode == "tunnel":
            if kind == "mappings" and not event["items"]:
                command("addMapping", local=18880, host="127.0.0.1", port=18881)
            if kind == "mappingListener":
                assert event["listening"]
                with socket.create_connection(("127.0.0.1", 18880), timeout=12) as sock:
                    sock.sendall(b"GET / HTTP/1.0\r\n\r\n")
                    assert b"200 OK" in sock.recv(256)
                command("removeMapping", local=18880)
                break
    Path(mode + ".passed").touch()
    command("close")


def request(path, body=None, token=None):
    req = urllib.request.Request("http://127.0.0.1:18881/v1/" + path)
    if token:
        req.add_header("Authorization", "Bearer " + token)
    if body is not None:
        req.add_header("Content-Type", "application/json")
        req.data = json.dumps(body).encode()
    with urllib.request.urlopen(req, timeout=5) as response:
        return json.load(response)


@contextlib.contextmanager
def process(*args):
    host = args == ("meetdesk-headless", "run")
    if host and PLATFORM == "macos" and Path("/usr/bin/sandbox-exec").exists():
        # Block access to the GUI services for the host, CM and PTY. The
        # controller runs independently, like a client on another computer.
        profile = ('(version 1)(allow default)(deny mach-lookup '
                   '(global-name-regex #"^com[.]apple[.](windowserver|WindowServer|pasteboard|Pasteboard)"))')
        args = ("/usr/bin/sandbox-exec", "-p", profile, *args)
    flags = subprocess.CREATE_NEW_PROCESS_GROUP if WINDOWS and host else 0
    child = subprocess.Popen(args, creationflags=flags)
    try:
        yield child
    finally:
        if WINDOWS and host and child.poll() is None:
            child.send_signal(signal.CTRL_BREAK_EVENT)
        else:
            child.terminate()
        try:
            child.wait(timeout=10)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
            raise


def wait_for(check):
    for _ in range(120):
        if result := check():
            return result
        time.sleep(0.25)
    raise TimeoutError(check)


def test():
    os.environ["HOME"] = os.getcwd()
    script = Path(__file__).resolve()
    if WINDOWS:
        os.environ["LOCALAPPDATA"] = os.getcwd()
        # CreateProcess needs a runnable program rather than a Python shebang.
        os.environ["MEETDESK_TEST_PYTHON"] = sys.executable
        os.environ["MEETDESK_TEST_SCRIPT"] = str(script)
        script = Path("frontend.cmd").resolve()
        script.write_text('@echo off\n"%MEETDESK_TEST_PYTHON%" "%MEETDESK_TEST_SCRIPT%" %1 %2\n')
    os.environ["MEETDESK_QT_FRONTEND"] = str(script)
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS", "XDG_CONFIG_HOME"):
        os.environ.pop(key, None)
    password = secrets.token_hex()
    # hbbr reserves loopback TCP connections for its admin console.
    ip = os.getenv("MEETDESK_TEST_RELAY_IP") or socket.gethostbyname(socket.gethostname())
    assert not ipaddress.ip_address(ip).is_loopback, "Set MEETDESK_TEST_RELAY_IP to a local LAN address"
    relay = ip + ":21117"
    with contextlib.ExitStack() as stack:
        stack.enter_context(process("hbbs", "-b", "127.0.0.1", "-k", "_", "-r", relay))
        wait_for(Path("id_ed25519.pub").exists)
        stack.enter_context(process("hbbr", "-b", ip, "-k", "_"))
        network = dict(rendezvous="127.0.0.1:21116", relay=relay,
                       key=Path("id_ed25519.pub").read_text().strip(), forceRelay=True)
        Path("meetdesk-server.json").write_text(json.dumps(dict(
            listen="127.0.0.1:18881", devicesFile="devices.json",
            accounts={"test": password}, transport=network)))
        stack.enter_context(process("meetdesk-server"))
        time.sleep(1)
        login = ["meetdesk-headless", "login", "http://127.0.0.1:18881", "test"]
        subprocess.run(login, input=password.encode(), check=True)
        config = Path("MeetDeskHeadless/login.dat" if WINDOWS else ".config/meetdesk-headless/login.json")
        original = config.read_bytes()
        if WINDOWS:
            assert password.encode() not in original
        else:
            assert config.stat().st_mode & 0o777 == 0o600
            assert password.encode() not in original and json.loads(original)["refresh_token"]
        assert subprocess.run(login, input=b"wrong").returncode
        assert config.read_bytes() == original
        viewer = request("login", dict(username="test", password=password, name="viewer",
                                       platform=PLATFORM, arch="test", installKey=secrets.token_hex(32)))
        token = viewer["token"]
        with process("meetdesk-headless", "run") as host:
            def ready():
                assert host.poll() is None
                devices = request("devices", token=token)
                return next((d["id"] for d in devices if d["platform"] == PLATFORM + "-headless"
                             and d["online"] and d["sharing"]), None)

            target = wait_for(ready)
            Path("source").write_bytes(os.urandom(65536))
            for mode in ("control", "view", "terminal", "files", "tunnel"):
                request("pulse", {"signaling_online": True}, token)
                try:
                    grant = request("sessions", dict(target=target, mode=mode), token)
                except urllib.error.HTTPError as exc:
                    assert mode in ("control", "view") and exc.code == 409
                    continue
                assert mode not in ("control", "view")
                settings = dict(profile=dict(id=grant["controller"], network=network),
                                grant=grant, tool=mode)
                with subprocess.Popen(["meetdesk-native", "viewer"], stdin=subprocess.PIPE) as client:
                    client.stdin.write(json.dumps(settings).encode() + b"\n")
                    client.stdin.flush()
                    try:
                        assert client.wait(timeout=25) == 0
                    finally:
                        client.kill()
                assert Path(mode + ".passed").exists(), mode
                if mode == "files":
                    assert Path("received").read_bytes() == Path("source").read_bytes()
                    assert Path("download").read_bytes() == Path("source").read_bytes()
        assert not any(d["sharing"] for d in request("devices", token=token))
        with process("meetdesk-headless", "run") as host:
            assert wait_for(ready) == target
            assert subprocess.run(["meetdesk-headless", "logout"]).returncode
        subprocess.run(["meetdesk-headless", "logout"], check=True)
        assert not config.exists()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--meetdesk-session"]:
        frontend(sys.argv[2])
    else:
        with tempfile.TemporaryDirectory() as directory, contextlib.chdir(directory):
            test()
