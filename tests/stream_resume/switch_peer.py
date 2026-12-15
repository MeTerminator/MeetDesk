"""Synthetic control peer, confined to a single local PatternHost."""
from pathlib import Path
import os
import re
import select
import socket
import struct
import subprocess
import sys
import time

import message_pb2 as m

LOCAL = "127.0.0.1"
HEADER = struct.Struct(">IBih")


def read_frame(conn):
    def take(n):
        data = bytearray()
        while len(data) < n:
            chunk = conn.recv(n - len(data))
            if not chunk:
                raise EOFError("short control frame")
            data.extend(chunk)
        return bytes(data)

    first = take(1)
    extra = first[0] & 3
    size = int.from_bytes(first + (take(extra) if extra else b""), "little") >> 2
    if not 0 < size <= 65536:
        raise ValueError("invalid control length")
    return m.Message.FromString(take(size))


def run(conn, port, token, cert, picture):
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    conn.settimeout(8)
    channels = {}
    cycles = int(Path("fixture.json.cycles").read_text())
    transitions = []
    check_pointer = os.getenv("MEETDESK_TEST_POINTER") == "1"
    check_rates = Path("fixture.json.rates").exists()
    # FPS, Sunshine budget, RustDesk quality before the 8-bit shift, live size.
    # RustDesk keeps the 1280x720 desktop even while Sunshine is downscaled.
    rates = [(60, 8000, 434, 0, 0), (20, 1000, 54, 960, 540),
             (20, 8000, 434, 960, 540), (30, 8000, 434, 1280, 720),
             (5, 1000, 27, 1280, 720), (30, 8000, 434, 1280, 720),
             (30, 0, 651, 0, 0)]
    rate_step = 0
    seen = set()
    check_fallback = os.getenv("MEETDESK_TEST_FALLBACK") == "1"
    fallback_since = None
    recover_after = int(os.getenv("MEETDESK_TEST_STALL", "0"))
    requests = 0
    stall = resume_at = None
    moves = 0
    waiting_touch = False
    waiting_pad = 0
    received = set()
    forwarded = set()
    offered = False
    stages = {}
    trace = os.getenv("MEETDESK_TRACE_RELAY") == "1"
    rtsp = set()
    # Optionally withhold RTSP FIN until the first control packet. A client
    # waiting for EOF instead of the encrypted record length will time out.
    defer_fin = os.getenv("MEETDESK_DEFER_RTSP_FIN") == "1"
    pending_fin = []
    split_rtsp = os.getenv("MEETDESK_SPLIT_RTSP") == "1"

    def mark(stage):
        stages.setdefault(stage, time.monotonic())

    def send(message):
        body = message.SerializeToString()
        extra = 0 if len(body) < 64 else 1 if len(body) < 16384 else 2
        conn.sendall(((len(body) << 2) | extra).to_bytes(extra + 1, "little") + body)

    def forward(kind, channel, offset, data=b""):
        payload = HEADER.pack(1, kind, channel, offset) + data
        send(m.Message(misc=m.Misc(meetdesk_moonlight_relay=payload)))

    def close(channel):
        if channel in channels:
            channels.pop(channel).close()

    for offset in (9, 10, 11):
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.connect((LOCAL, port + offset))
        channels[-offset] = udp
    send(picture)
    while len(transitions) < cycles * 2 or (check_pointer and moves < cycles * 4) or fallback_since is not None:
        if fallback_since is not None and time.monotonic() - fallback_since > 2.5:
            raise TimeoutError("No refresh after missing first RustDesk keyframe")
        if stall is not None:
            elapsed = time.monotonic() - stall
            if resume_at is not None:
                if elapsed >= resume_at:
                    stall = None
                    send(m.Message(test_delay=m.TestDelay(last_delay=301)))
            elif Path("host.log").read_bytes().count(b"type [IDX_REQUEST_IDR_FRAME]") > previous_idrs:
                previous_idrs += 1
                requests += 1
                print(f"Host received IDR request {requests} after {elapsed:.3f}s", file=sys.stderr)
                if not 1.5 <= elapsed - 4 * (requests - 1) <= 3.8:
                    raise RuntimeError("Unexpected video recovery timing")
                if requests == recover_after:
                    # Hold the interruption long enough for the client readout to sample it.
                    resume_at = elapsed + .35
            elif elapsed > 8.5:
                raise TimeoutError("Missing recovery IDR request")
        if waiting_pad:
            step = (len(transitions) + 1) // 2
            rows = re.findall(rb"TEST_PAD ([-0-9 ]+)\n", Path("host.log").read_bytes())
            if waiting_pad == 1 and len(rows) >= (step - 1) * 5 + 2:
                send(m.Message(test_delay=m.TestDelay(last_delay=150 + step)))
                waiting_pad = 2
            if len(rows) >= step * 5:
                batch = [tuple(map(int, row.split())) for row in rows[(step - 1) * 5:]]
                held = (0, 1, 4096, 128, 64, 32767, -32767, -16383, 16384)
                idle = (0, 1, 0, 0, 0, 0, 0, 0, 0)
                removed = (0,) * 9
                if batch != [held, idle, removed, idle, removed]:
                    raise RuntimeError(f"Unexpected controller events: {rows}")
                print(f"Verified gamepad on stream {step}", file=sys.stderr)
                send(m.Message(test_delay=m.TestDelay(last_delay=200 + step)))
                waiting_pad = 0
        if waiting_touch:
            packets = re.findall(rb"TEST_TOUCH (\d+) (\d+) ([.0-9]+) ([.0-9]+)", Path("host.log").read_bytes())
            step = (len(transitions) + 1) // 2
            expected = [(1, 0), (3, 0), (2, 0), (1, 0), (7, 0),
                        (1, 1), (1, 2), (4, 1), (2, 2), (1, 3), (7, 0)]
            if len(packets) >= step * len(expected):
                batch = packets[(step - 1) * len(expected):]
                if ([(int(k), int(i)) for k, i, _, _ in batch] != expected
                        or any(batch[i][2:] != (b"0.25", b"0.75") for i in (0, 3, 5))
                        or any(batch[i][2:] != (b"0.75", b"0.25") for i in (1, 2, 6))):
                    raise RuntimeError(f"Unexpected native touches: {batch}")
                print(f"Verified native screen and tablet touches on stream {step}", file=sys.stderr)
                send(m.Message(test_delay=m.TestDelay(last_delay=100 + step)))
                waiting_touch = False
                waiting_pad = 1
        by_socket = {s: i for i, s in channels.items()}
        polling = waiting_touch or waiting_pad or fallback_since is not None
        ready, _, _ = select.select([conn, *by_socket], [], [], .01 if polling else 15)
        if not ready and polling:
            continue
        if not ready:
            raise TimeoutError("no traffic during kernel switch")
        for sock in ready:
            if sock is not conn:
                channel = by_socket[sock]
                if channels.get(channel) is not sock:
                    continue
                try:
                    data = sock.recv(16384)
                except (ConnectionRefusedError, ConnectionResetError):
                    # Audio pings may arrive before Sunshine binds its UDP sockets.
                    if channel < 0:
                        continue
                    close(channel)
                    forward(3, channel, 0)
                    continue
                if channel < 0:
                    # Ignore late datagrams from the previous paused worker.
                    if "rtsp" not in stages:
                        continue
                    if channel == -9:
                        if stall is not None:
                            continue
                        mark("video")
                    mark(f"host-udp{-channel}")
                    forwarded.add(-channel)
                    forward(4, 0, -channel, data)
                else:
                    if trace and channel in rtsp:
                        mark(f"{channel}-reply" if data else f"{channel}-eof")
                    if defer_fin and channel in rtsp and not data and "control" not in stages:
                        pending_fin.append(channel)
                    else:
                        if split_rtsp and channel in rtsp and len(data) > 24:
                            # Split inside the length field and before the final byte.
                            forward(1, channel, 0, data[:2])
                            forward(1, channel, 0, data[2:-1])
                            data = data[-1:]
                        forward(1 if data else 2, channel, 0, data)
                    if not data:
                        close(channel)
                continue
            message = read_frame(conn)
            if message.HasField("pointer_device_event"):
                raise RuntimeError("Unexpected RustDesk touch during stream switch")
            if message.HasField("mouse_event"):
                event = message.mouse_event
                # Two 160-point strokes on a 640-wide picture. The upper bar
                # moves right from center, the lower bar returns to center.
                expected = 959 if moves % 2 == 0 else 640
                if (not check_pointer or len(transitions) != moves // 2 + 1
                        or event.mask or event.modifiers or (event.x, event.y) != (expected, 360)):
                    raise RuntimeError(f"Unexpected pointer after {len(transitions)} switches: {event}")
                moves += 1
                # A unique delay probe acts as a receipt on the control channel.
                send(m.Message(test_delay=m.TestDelay(last_delay=moves)))
                continue
            misc = message.misc
            if check_fallback and misc.HasField("refresh_video"):
                if fallback_since is None or not misc.refresh_video:
                    raise RuntimeError("Unexpected RustDesk refresh")
                elapsed = time.monotonic() - fallback_since
                if not .65 <= elapsed <= 2.5:
                    raise RuntimeError(f"Unexpected RustDesk refresh after {elapsed:.3f}s")
                fallback_since = None
                send(picture)
                print(f"Recovered missing RustDesk picture after {elapsed:.3f}s", file=sys.stderr)
                continue
            if check_rates and (misc.HasField("meetdesk_stream_profile") or misc.HasField("option")):
                if rate_step >= len(rates) or len(transitions) != (1 if rate_step < len(rates) - 1 else 2):
                    raise RuntimeError("Rate update outside the expected kernel")
                fps, budget, quality, width, height = rates[rate_step]
                if misc.HasField("option"):
                    kind = "desktop"
                    if misc.option != m.OptionMessage(custom_fps=fps, custom_image_quality=quality << 8):
                        raise RuntimeError(f"Unexpected RustDesk options at step {rate_step}")
                else:
                    kind = "stream"
                    if not budget or misc.meetdesk_stream_profile != m.MeetdeskStreamProfile(
                            id=1, fps=fps, bitrate_kbps=budget, width=width, height=height):
                        raise RuntimeError(f"Unexpected Sunshine profile at step {rate_step}")
                if kind in seen:
                    raise RuntimeError(f"Duplicate {kind} rate update")
                seen.add(kind)
                if len(seen) == (2 if budget else 1):
                    if width:
                        print(f"video {fps} {budget} {width} {height} 0 0", flush=True)
                    elif budget:
                        print(f"profile {fps} {budget}", flush=True)
                    rate_step += 1
                    seen.clear()
                    send(m.Message(test_delay=m.TestDelay(last_delay=500 + rate_step)))
                continue
            if misc.HasField("meetdesk_embedded_request"):
                if offered or misc.meetdesk_embedded_request.id != 1:
                    # Record only timing and stage names, never relay payloads or credentials.
                    tail = Path("host.log").read_bytes().rsplit(b"New streaming session started", 1)[-1]
                    milestones = {key: tail.count(key.encode()) for key in
                                  ("Initialized new control", "Received ping", "Session ended", "Error:", ": Ping Timeout")}
                    origin = stages.get("https", time.monotonic())
                    timings = {key: round(1000 * (value - origin)) for key, value in stages.items()}
                    elapsed = round(1000 * (time.monotonic() - origin))
                    raise RuntimeError(f"Another offer after {len(transitions)} switches, "
                                       f"{elapsed} ms since discovery, host {milestones}, stages {timings}")
                request = misc.meetdesk_embedded_request
                if request.gamepad != check_pointer or request.touchscreen != check_pointer:
                    raise RuntimeError("unexpected control capabilities requested")
                offered = True
                offer = m.MeetdeskStreamOffer(id=1, port=port + 10000,
                                              token=token, certificate=cert, touchscreen=check_pointer,
                                              gamepad=check_pointer)
                send(m.Message(misc=m.Misc(meetdesk_stream_offer=offer)))
            elif misc.HasField("meetdesk_embedded_active"):
                transitions.append(misc.meetdesk_embedded_active)
                if transitions[-1] != len(transitions) % 2:
                    raise RuntimeError(f"invalid activation order {transitions}")
                if transitions[-1] == 0:
                    if not {9, 10} <= received.intersection(forwarded):
                        raise RuntimeError(f"Missing video/control traffic: {received}, {forwarded}")
                    received.clear()
                    forwarded.clear()
                    print("pause", flush=True)  # stdout feeds PatternHost stdin
                    if check_fallback and len(transitions) == 2:
                        fallback_since = time.monotonic()
                    else:
                        send(picture)
                    stages.clear()
                    rtsp.clear()
                else:
                    if recover_after and len(transitions) == 1:
                        previous_idrs = Path("host.log").read_bytes().count(b"type [IDX_REQUEST_IDR_FRAME]")
                        stall = time.monotonic()
                    waiting_touch = check_pointer
                    start = stages["https"]
                    print("Relay", len(transitions) // 2 + 1,
                          {k: round((v - start) * 1000) for k, v in stages.items()}, file=sys.stderr)
            elif misc.HasField("meetdesk_moonlight_relay"):
                raw = misc.meetdesk_moonlight_relay
                epoch, kind, channel, offset = HEADER.unpack_from(raw)
                if not offered or epoch != 1:
                    raise RuntimeError("unexpected relay round")
                data = raw[HEADER.size:]
                if kind == 0 and offset in (-5, 21) and channel > 0 and len(channels) < 19:
                    mark("https" if offset == -5 else "rtsp")
                    if offset == 21:
                        rtsp.add(channel)
                        if trace:
                            mark(f"{channel}-open")
                    tcp = socket.create_connection((LOCAL, port + offset), timeout=3)
                    tcp.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    channels[channel] = tcp
                elif kind == 4 and offset in (9, 10, 11):
                    if "rtsp" not in stages:
                        continue
                    if offset == 10:
                        if defer_fin and "control" not in stages:
                            if not pending_fin:
                                raise RuntimeError("No deferred RTSP close tested")
                            for completed in pending_fin:
                                forward(2, completed, 0)
                            pending_fin.clear()
                        mark("control")
                    mark(f"client-udp{offset}")
                    received.add(offset)
                    try:
                        channels[-offset].send(data)
                    except (ConnectionRefusedError, ConnectionResetError):
                        continue
                elif channel > 0 and channel in channels:
                    if kind == 1:
                        if trace and channel in rtsp:
                            mark(f"{channel}-request")
                        channels[channel].sendall(data)
                    elif kind == 2:
                        channels[channel].shutdown(socket.SHUT_WR)
                    elif kind == 3:
                        close(channel)
    if check_rates:
        launches = re.findall(rb"TEST_RATES ([0-9 ]+)\n", Path("host.log").read_bytes())
        if rate_step != len(rates) or launches != [b"1280 720 60 14000"] + [b"1280 720 30 12000"] * (cycles - 1):
            raise RuntimeError(f"Rate step {rate_step}, unexpected RTSP settings {launches}")
        print(f"Verified live resize, rate changes, cover, restore and {cycles - 1} warm resumes", file=sys.stderr)
    if check_pointer:
        print(f"Verified {moves} portrait letterbox moves across {len(transitions)} switches", file=sys.stderr)

        def expect_mouse(x, mask):
            while True:
                message = read_frame(conn)
                if check_fallback and message.misc.HasField("refresh_video"):
                    raise RuntimeError("Unexpected refresh after RustDesk picture")
                if message.HasField("pointer_device_event"):
                    raise RuntimeError("Unexpected touch after screen gesture")
                if message.HasField("mouse_event"):
                    break
            event = message.mouse_event
            if event.modifiers or (event.x, event.y, event.mask) != (x, 360, mask):
                raise RuntimeError(f"Expected mouse event {(x, 360, mask)}, got {event}")

        # A stroke, a canceled pinch and two taps during the pad handoff.
        # Reject mouse emulation, including a delayed floating-pad click.
        t = m.MeetDeskTouch
        for phase, x, y in [(t.DOWN, 320, 539), (t.MOVE, 959, 180), (t.UP, 959, 180),
                            (t.DOWN, 320, 539), (t.CANCEL, None, None),
                            (t.DOWN, 320, 360), (t.UP, 320, 360),
                            (t.DOWN, 959, 360), (t.UP, 959, 360)]:
            while True:
                message = read_frame(conn)
                if message.HasField("mouse_event"):
                    raise RuntimeError(f"Unexpected emulated mouse: {message.mouse_event}")
                if message.HasField("pointer_device_event"):
                    break
            contact = message.pointer_device_event.meetdesk_touch
            if contact.phase != phase or (x is not None and (contact.x, contact.y) != (x, y)):
                raise RuntimeError(f"Expected touch {(phase, x, y)}, got {contact}")
        print("Verified native RustDesk screen touch without mouse events", file=sys.stderr)
        send(m.Message(test_delay=m.TestDelay(last_delay=401)))
        print("Verified floating pad handoff to direct touch", file=sys.stderr)

        expect_mouse(320, 0)
        expect_mouse(959, 0)
        send(m.Message(test_delay=m.TestDelay(last_delay=403)))
        print("Verified floating pad handoff to hardware hover", file=sys.stderr)

        # Double-tap and drag in the lower black bar at 2x zoom.
        for x, mask in ((959, 0), (959, 9), (799, 0), (799, 10)):
            expect_mouse(x, mask)
        if check_fallback:
            # Keep the final static desktop open beyond the one-second retry.
            deadline = time.monotonic() + 1.2
            while select.select([conn], [], [], max(0, deadline - time.monotonic()))[0]:
                if read_frame(conn).misc.HasField("refresh_video"):
                    raise RuntimeError("Unnecessary refresh on a static desktop")
            print("Verified no refresh after successful fallback", file=sys.stderr)
        send(m.Message(test_delay=m.TestDelay(last_delay=402)))
        print("Verified zoomed portrait letterbox drag", file=sys.stderr)
    # Keep the control connection alive until the client verifies the final picture.
    while conn.recv(4096):
        pass


if __name__ == "__main__":
    frame = subprocess.check_output([
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=1280x720",
        "-frames:v", "1", "-c:v", "libvpx-vp9", "-f", "ivf", "pipe:1"
    ])
    picture = m.Message()
    picture.video_frame.vp9s.frames.add(key=True, data=frame[44:])
    with socket.socket() as listener:
        listener.bind((LOCAL, 0))
        listener.listen(1)
        listener.settimeout(12)
        if os.getenv("MEETDESK_TEST_POINTER") == "1":
            Path("fixture.json.pointer").touch()
        if os.getenv("MEETDESK_TEST_STALL") in ("1", "2"):
            Path("fixture.json.stall").touch()
        Path("offer.tmp").write_text(str(listener.getsockname()[1]))
        Path("offer.tmp").replace("fixture.json")
        with listener.accept()[0] as conn:
            run(conn, int(sys.argv[1]), sys.stdin.readline().strip(),
                Path("credentials/cacert.pem").read_text(), picture)
