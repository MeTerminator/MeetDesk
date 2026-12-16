"""Exercise immediate routing to a returning host. Requires protoc and a local hbbs."""

from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


PROTOS = Path(__file__).resolve().parents[1] / "vendor/rustdesk-server/libs/hbb_common/protos"
ADDRESS = ("127.0.0.1", 39116)


def message(data):
    return subprocess.check_output(
        ["protoc", "--encode=hbb.RendezvousMessage", "rendezvous.proto"],
        cwd=PROTOS, input=data.encode())


def check(binary, directory):
    register = message('register_pk { id:"12345678" uuid:"same-device" pk:"same-key" }')
    ack = message("register_pk_response {}")
    connect = message('punch_hole_request { id:"12345678" licence_key:"test" }')
    with subprocess.Popen([binary, "-b", ADDRESS[0], "-p", str(ADDRESS[1]), "-k", "test"],
                          cwd=directory, stdout=subprocess.DEVNULL) as server:
        try:
            for _ in range(100):
                if server.poll() is not None:
                    raise RuntimeError("hbbs exited during startup")
                try:
                    with socket.create_connection(ADDRESS, timeout=1):
                        break
                except ConnectionRefusedError:
                    time.sleep(.05)
            else:
                raise TimeoutError("hbbs did not start")
            with socket.socket(type=socket.SOCK_DGRAM) as host:
                host.settimeout(2)
                host.connect(ADDRESS)
                host.send(register)
                if host.recv(1024) != ack:
                    raise RuntimeError("Registration failed")
                with socket.create_connection(ADDRESS, timeout=2) as viewer:
                    # RustDesk's short frame header stores the length in the top six bits.
                    viewer.sendall(bytes([len(connect) << 2]) + connect)
                    packet = host.recv(4096)
                    decoded = subprocess.check_output(
                        ["protoc", "--decode=hbb.RendezvousMessage", "rendezvous.proto"],
                        cwd=PROTOS, input=packet)
                    if not decoded.startswith((b"punch_hole {", b"fetch_local_addr {")):
                        raise RuntimeError(decoded)
        finally:
            server.terminate()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        for attempt in range(2):
            check(Path(sys.argv[1]).resolve(), directory)
            print("Restart" if attempt else "Fresh registration", "routed immediately", flush=True)
