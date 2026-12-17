"""Interactive Wayland test. Select a monitor in the system sharing dialog."""

import argparse
import array
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time

import dbus
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib


def request(bus, method, *args, **options):
    loop = GLib.MainLoop()
    responses = []
    token = "meetdesk_" + secrets.token_hex(8)
    sender = bus.get_unique_name()[1:].replace(".", "_")
    path = f"/org/freedesktop/portal/desktop/request/{sender}/{token}"

    def receive(status, result):
        responses.append((status, result))
        loop.quit()

    match = bus.add_signal_receiver(receive, signal_name="Response", path=path,
                                    dbus_interface="org.freedesktop.portal.Request",
                                    bus_name="org.freedesktop.portal.Desktop")

    def timeout():
        loop.quit()
        return GLib.SOURCE_REMOVE

    timer = GLib.timeout_add_seconds(90, timeout)
    try:
        if method(*args, dict(options, handle_token=token)) != path:
            raise RuntimeError("Unexpected request object path")
        loop.run()
        if not responses or responses[0][0] != 0:
            raise RuntimeError("Screen selection cancelled, timed out or denied")
        return responses[0][1]
    finally:
        if loop.get_context().find_source_by_id(timer):
            GLib.source_remove(timer)
        match.remove()


def check_stream(executable, portal, session, stream, data):
    node, props = stream
    w, h = props["size"]
    x, y = props.get("position", (0, 0))
    (data / "apps.json").write_text('{"env":{},"apps":[{"name":"Desktop"}]}')
    (data / "sunshine.conf").write_text("capture = portal\n")
    host, child = socket.socketpair()
    with host, child, (data / "test.log").open("w+") as log:
        env = dict(os.environ, MEETDESK_SUNSHINE_DATA=str(data),
                   MEETDESK_SUNSHINE_SESSION=secrets.token_hex(32),
                   MEETDESK_SUNSHINE_DISPLAY=f"portal-{node}",
                   MEETDESK_PORTAL=f"{child.fileno()} {node} {w} {h} {x} {y}")
        with subprocess.Popen(
            [executable, f"port={35000 + secrets.randbelow(20000)}", "--meetdesk-display-stream"],
            cwd=executable.parent, env=env, pass_fds=(child.fileno(),),
            stdin=subprocess.PIPE, stdout=log, stderr=log,
        ) as process:
            try:
                child.close()
                host.settimeout(0.1)
                deadline = time.monotonic() + 40
                count = 0
                while time.monotonic() < deadline:
                    messages = (data / "test.log").read_text(errors="replace")
                    if count and "Found H.264 encoder:" in messages and " -> streaming" in messages:
                        break
                    if "Video failed to find working encoder" in messages:
                        raise RuntimeError("Encoder failed to start")
                    try:
                        message = host.recv(1)
                    except socket.timeout:
                        continue
                    if message != b"\x01":
                        raise RuntimeError("Unexpected PipeWire request")
                    fd = portal.OpenPipeWireRemote(session, {}).take()
                    try:
                        host.sendmsg([b"\x01"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS,
                                                 array.array("i", [fd]))])
                        count += 1
                    finally:
                        os.close(fd)
                else:
                    raise RuntimeError("No active H.264 portal capture")
                print(f"Sunshine selected H.264 on {w}x{h} with {count} PipeWire connections")
                process.stdin.close()
                assert process.wait(timeout=8) == 0
            except BaseException:
                process.kill()
                process.wait()
                log.seek(0)
                print(log.read(), file=sys.stderr)
                raise


def main(executable, multiple):
    # Check runtime plugins before asking the user to grant remote control.
    try:
        subprocess.run(["gst-inspect-1.0", "pipewiresrc"], stdout=subprocess.DEVNULL,
                       timeout=15, check=True)
    except FileNotFoundError:
        sys.exit("Install the GStreamer tools (gst-inspect-1.0 and gst-launch-1.0).")
    except subprocess.CalledProcessError:
        sys.exit("Cannot load pipewiresrc. Check gstreamer1.0-pipewire (Ubuntu/Debian), "
                 "pipewire-gstreamer (Fedora) or gst-plugin-pipewire (Arch Linux).")
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    service = "org.freedesktop.portal.Desktop"
    portal = dbus.Interface(bus.get_object(service, "/org/freedesktop/portal/desktop"),
                            "org.freedesktop.portal.ScreenCast")
    remote = dbus.Interface(bus.get_object(service, "/org/freedesktop/portal/desktop"),
                            "org.freedesktop.portal.RemoteDesktop")
    result = request(bus, remote.CreateSession, session_handle_token="md_" + secrets.token_hex(8))
    session = dbus.ObjectPath(result["session_handle"])
    try:
        request(bus, remote.SelectDevices, session, types=dbus.UInt32(3))
        request(bus, portal.SelectSources, session, types=dbus.UInt32(1), multiple=multiple)
        streams = request(bus, remote.Start, session, "")["streams"]
        if len({node for node, _ in streams}) < (2 if multiple else 1):
            raise RuntimeError("Not enough distinct screens were shared")
        for stream in streams:
            print(f"Checking portal node {stream[0]}")
            # Exercise the same GStreamer consumer used for RustDesk before switching.
            fd = portal.OpenPipeWireRemote(session, {}).take()
            try:
                subprocess.run(["gst-launch-1.0", "-q", "pipewiresrc", f"fd={fd}",
                                f"path={stream[0]}", "num-buffers=1", "always-copy=true",
                                "keepalive-time=1000", "!", "videoconvert", "!", "fakesink"],
                               pass_fds=(fd,), timeout=15, check=True)
            finally:
                os.close(fd)
            with tempfile.TemporaryDirectory() as directory:
                check_stream(executable, portal, session, stream, Path(directory))
    finally:
        # KDE can destroy the session when the picker is cancelled. Keep
        # the original denial visible instead of reporting a second Close.
        failed = sys.exc_info()[0] is not None
        try:
            bus.get_object(service, session, introspect=False).Close(
                dbus_interface="org.freedesktop.portal.Session")
        except dbus.DBusException as error:
            if not failed or error.get_dbus_name() not in {
                "org.freedesktop.DBus.Error.UnknownMethod",
                "org.freedesktop.DBus.Error.UnknownObject",
            }:
                raise
    try:
        portal.OpenPipeWireRemote(session, {})
    except dbus.DBusException as error:
        if error.get_dbus_name() not in {
            "org.freedesktop.DBus.Error.AccessDenied",
            "org.freedesktop.portal.Error.NotAllowed",
            "org.freedesktop.portal.Error.InvalidArgument",
        }:
            raise
        print("The portal rejected a new connection after session closure.")
    else:
        raise AssertionError("Closed session still accepted new connections")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--multiple", action="store_true", help="Require at least two selected monitors")
    args = parser.parse_args()
    main(args.executable.resolve(), args.multiple)
