"""Loopback test peer. All data is synthetic. Never starts a shell or shares the file system."""

import http.server
import urllib.parse
import signal
import tempfile
import sys
import threading, socket, json, ssl, time, hashlib, subprocess, urllib.request, base64, traceback, atexit
import message_pb2 as m, rendezvous_pb2 as r
from nacl.signing import SigningKey
from nacl.public import PrivateKey, PublicKey, Box
from nacl.secret import SecretBox
from websockets.sync.server import serve as ws_serve

wireless = "--wireless" in sys.argv
windows = "--windows" in sys.argv or wireless
unicode_files = {"/unicode/\u00e9.txt": b"one", "/unicode/e\u0301.txt": b"two"}
catalog = [
    {"id": f"{index:064x}", "name": name}
    for index, name in enumerate(["Alpha Editor", "Beta Viewer", "Gamma Notes"], 1)
]
sign, host = SigningKey.generate(), SigningKey.generate()
addr = "127.0.0.1"
# Each disposable simulator registers a new installation. Keep its registrations
# local to the test run so repeated runs cannot exhaust the account device limit.
registry = tempfile.TemporaryDirectory(prefix="meetdesk-fixture-")
cfg = dict(
    listen=addr + ":43781",
    tlsCert="host.pem",
    tlsKey="host.key",
    devicesFile=registry.name + "/devices.json",
    accounts={"fixture": "fixture-test"},
    transport=dict(
        rendezvous=addr + ":43782",
        relay=addr + ":43783",
        key=base64.b64encode(bytes(sign.verify_key)).decode(),
        forceRelay=True,
    ),
)
json.dump(cfg, open("test.json", "w"))
p = subprocess.Popen(["../../target/debug/meetdesk-server", "test.json"])
atexit.register(p.terminate)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
ctx = ssl.create_default_context(cafile="ca.pem")
for _ in range(100):
    if p.poll() is not None:
        raise RuntimeError("account server exited")
    try:
        with socket.create_connection((addr, 43781), timeout=0.2):
            break
    except OSError:
        time.sleep(0.1)
else:
    raise TimeoutError("account server unavailable")
token = ""


def call(path, data, method="POST"):
    req = urllib.request.Request(
        "https://127.0.0.1:43781/v1/" + path,
        json.dumps(data).encode(),
        {"Content-Type": "application/json", "Authorization": "Bearer " + token},
        method=method,
    )
    raw = urllib.request.urlopen(req, context=ctx).read()
    return json.loads(raw) if raw else None


login = call(
    "login",
    dict(
        username="fixture",
        password="fixture-test",
        name="Fixture Wireless" if wireless else "Fixture Windows" if windows else "Fixture",
        installKey=("ac" if windows else "ab") * 32,
        arch="arm64",
        platform="windows" if windows else "android",
    ),
)
token = login["token"]
target = "m" + login["deviceId"][:23]


def pulse():
    return call("pulse", {"signaling_online": True})["grants"]


pulse()
call("sharing", {"enabled": True}, "PUT")


def beat():
    offered = set()
    while True:
        time.sleep(0.25 if wireless else 2)
        pulse()
        if wireless:
            for device in call("devices", None, "GET"):
                status = device.get("wirelessDisplay", {})
                if status.get("ready") and (device["id"] not in offered or status.get("state") == "declined"):
                    if status.get("state") == "declined":
                        # Allow the UI test to observe dismissal before sending a new invite.
                        print("WIRELESS declined", flush=True)
                        time.sleep(2)
                    call("wireless-display", {"action": "invite", "device": device["id"]})
                    offered.add(device["id"])


threading.Thread(target=beat, daemon=True).start()


def serve(port, handler):
    with socket.create_server((addr, port)) as server:
        while True:
            s, _ = server.accept()
            threading.Thread(target=run, args=(s, handler), daemon=True).start()


def run(s, handler):
    try:
        with s, s.makefile("rb") as f:

            def read():
                b = f.read(1)
                if not b:
                    raise EOFError()
                n = int.from_bytes(b + f.read(b[0] & 3), "little") >> 2
                return f.read(n)

            def send(b):
                e = sum(len(b) >= i for i in (64, 16384, 4194304))
                s.sendall(((len(b) << 2) + e).to_bytes(e + 1, "little") + b)

            handler(read, send)
    except (EOFError, ConnectionResetError):
        pass
    except:
        traceback.print_exc()


def identity(key, pk):
    return bytes(
        key.sign(r.IdPk(id=target, pk=bytes(pk), kx_version=1).SerializeToString())
    )


def rendezvous(read, send):
    q = r.RendezvousMessage.FromString(read()).punch_hole_request
    assert q.id == target
    send(
        r.RendezvousMessage(
            relay_response=r.RelayResponse(
                uuid="fixture", pk=identity(sign, host.verify_key)
            )
        ).SerializeToString()
    )


reject_reconnect = set()

def extend_display(req, put, get):
    assert req.option.disable_audio == m.OptionMessage.Yes
    assert req.option.disable_clipboard == m.OptionMessage.Yes
    panel = m.DisplayInfo(name="physical", width=128, height=96)
    extra = m.DisplayInfo(name="extra", x=128, width=128, height=96)
    put(m.Message(login_response=m.LoginResponse(peer_info=m.PeerInfo(
        platform="Windows", version="1.5.3", displays=[panel], meetdesk_touch_supported=True,
        platform_additions='{"meetdesk_native_displays":true}'))))
    create = get()
    assert create.misc.HasField("toggle_virtual_display") and create.misc.toggle_virtual_display.on
    assert create.misc.toggle_virtual_display.display == 0
    put(m.Message(message_box=m.MessageBox(
        msgtype="meetdesk-display-updated", title='{"extra":7}')))
    put(m.Message(peer_info=m.PeerInfo(displays=[panel, extra])))
    assert get().misc.switch_display.display == 1
    assert list(get().misc.capture_displays.set) == [1]
    # These malformed frames must never reach a decoder.
    put(m.Message(video_frame=m.VideoFrame(display=1)))
    put(m.Message(misc=m.Misc(switch_display=m.SwitchDisplay(
        display=1, x=128, width=128, height=96))))
    put(m.Message(video_frame=m.VideoFrame(display=0)))
    frame = m.VideoFrame(display=1)
    frame.vp8s.frames.add(data=open("test.ivf", "rb").read()[44:], key=True)
    put(m.Message(video_frame=frame))
    events = []
    while True:
        msg = get()
        if msg.misc.HasField("option") or msg.misc.refresh_video:
            continue
        assert msg.pointer_device_event.HasField("meetdesk_touch")
        touch = msg.pointer_device_event.meetdesk_touch
        events.append(touch.phase)
        assert extra.x <= touch.x < extra.x + 128 and extra.y <= touch.y < extra.y + 96
        if touch.phase != m.MeetDeskTouch.UP:
            continue
        assert events == [m.MeetDeskTouch.DOWN, m.MeetDeskTouch.UP]
        print("WIRELESS touch", flush=True)
        events = []
        if extra.x == 128:
            extra.x = -128
            put(m.Message(peer_info=m.PeerInfo(displays=[panel, extra])))
        elif extra.x == -128:
            extra.x, extra.y = 0, -96
            put(m.Message(misc=m.Misc(switch_display=m.SwitchDisplay(
                display=1, y=-96, width=128, height=96))))
        else:
            displays = [d["wirelessDisplay"] for d in call("devices", None, "GET")
                        if d.get("wirelessDisplay", {}).get("state") == "connected"]
            assert len(displays) == 1
            call("wireless-display", {"action": "stop", "id": displays[0]["id"]})
            print("WIRELESS verified touch, layout and disconnect", flush=True)

def relay(read, send):
    q = r.RendezvousMessage.FromString(read()).request_relay
    assert q.id == target
    key = PrivateKey.generate()
    send(
        m.Message(
            signed_id=m.SignedId(id=identity(host, key.public_key))
        ).SerializeToString()
    )
    client = m.Message.FromString(read()).public_key
    master = Box(key, PublicKey(client.asymmetric_value)).decrypt(
        client.symmetric_value, bytes(24)
    )

    def sub(d):
        return SecretBox(
            hashlib.blake2b(
                b"rdkx-spl"
                + bytes([d])
                + (1).to_bytes(4, "little") * 2
                + client.asymmetric_value
                + bytes(key.public_key),
                key=master,
                digest_size=32,
            ).digest()
        )

    tx, rx = sub(2), sub(1)
    a = b = 0

    def put(msg):
        nonlocal a
        a += 1
        send(tx.encrypt(msg.SerializeToString(), a.to_bytes(24, "little")).ciphertext)

    def get():
        nonlocal b
        b += 1
        return m.Message.FromString(rx.decrypt(read(), b.to_bytes(24, "little")))

    put(m.Message(hash=m.Hash(salt="salt", challenge="test")))
    req = get().login_request
    sha = lambda x: hashlib.sha256(x).digest()
    grant = next(
        g
        for g in pulse()
        if sha(sha(g["secret"].encode() + b"salt") + b"test") == req.password
    )
    mode = grant["mode"]
    print("LOGIN", mode, flush=True)
    if wireless:
        assert mode == "control" and grant["wirelessDisplay"]
        return extend_display(req, put, get)
    platform = "Windows" if windows else "Android"
    # A synthetic macOS terminal can share the ordinary loopback peer. The
    # Android terminal continues to exercise the no-challenge login path.
    if mode == "terminal" and req.terminal.meetdesk_verify:
        platform = "Windows" if windows else "macOS"
        put(m.Message(misc=m.Misc(meetdesk_terminal_challenge=platform)))
        probe = m.Message(test_delay=m.TestDelay(last_delay=37))
        put(probe)
        assert get() == probe
        reply = get()
        assert reply.misc.HasField("meetdesk_terminal_password")
        if reply.misc.meetdesk_terminal_password != b"fixture-local-only":
            put(m.Message(login_response=m.LoginResponse(error="验证失败")))
            return
    put(
        m.Message(
            login_response=m.LoginResponse(
                peer_info=m.PeerInfo(
                    platform=platform,
                    version="1.5.1" if windows else "",
                    meetdesk_start_menu_supported=windows,
                    meetdesk_touch_supported=mode == "control",
                    resolutions=m.SupportedResolutions(
                        resolutions=[m.Resolution(width=16*n, height=12*n) for n in range(20, 7, -1)]
                    ) if windows else None,
                    platform_additions='{"meetdesk_download_offsets":true}',
                    features=m.Features(port_forward_mux=True), displays=[m.DisplayInfo(width=128, height=96)]
                )
            )
        )
    )
    if mode in ["control", "view"]:
        if windows and mode == "control":
            put(m.Message(misc=m.Misc(meetdesk_logon_screen=True)))
        frame = m.VideoFrame()
        # The control peer offers both codecs. The viewing peer only has AVC.
        caps = req.option.supported_decoding
        if mode == "control" and caps.ability_h265 and caps.prefer == m.SupportedDecoding.H265:
            frame.h265s.frames.add(data=open("test.hevc", "rb").read(), key=True)
        elif caps.ability_h264:
            frame.h264s.frames.add(data=open("test.h264", "rb").read(), key=True)
        else:
            frame.vp8s.frames.add(data=open("test.ivf", "rb").read()[44:], key=True)
        print("VIDEO", mode, caps.prefer, frame.WhichOneof("union"), flush=True)
        put(m.Message(video_frame=frame))
    # Synthetic files announce six bytes but initially deliver only three.
    revision = time.time_ns()
    attempts = {}
    offsets = {}
    awaiting_cancel = None
    upload = bytearray()
    upload_id = None
    upload_name = None
    rejected_upload = False
    pasted = []
    mouse_masks = []
    touches = []
    keyboard = None
    clipboard_pause = None
    display_phase = "panel"
    listed_name = "test.txt"
    while True:
        msg = get()
        print(mode, msg.WhichOneof("union"), flush=True)
        if windows and mode == "control":
            if msg.misc.restart_remote_device or msg.misc.meetdesk_shutdown:
                print("POWER unexpected", flush=True)
            if msg.misc.option.disable_audio == m.OptionMessage.Yes:
                print("MENU mute", flush=True)
            if msg.key_event == m.KeyEvent(chr=ord("d"), modifiers=[m.Meta], press=True):
                print("MENU show desktop", flush=True)
        if mode == "view":
            assert not msg.HasField("key_event")
            assert not msg.HasField("mouse_event")
            assert not msg.HasField("pointer_device_event")
            # A viewer refresh starts the hot-unplug scenario. Only publish
            # the restored picture after the viewer resubscribes to display 0.
            if not windows:
                panel = m.DisplayInfo(name="panel", width=128, height=96)
                if msg.misc.refresh_video:
                    if display_phase == "panel":
                        second = m.DisplayInfo(name="external", x=128, width=128, height=96)
                        put(m.Message(peer_info=m.PeerInfo(displays=[panel, second])))
                        put(m.Message(misc=m.Misc(switch_display=m.SwitchDisplay(
                            display=1, x=128, width=128, height=96))))
                        display_phase = "switching"
                    elif display_phase == "switching":
                        frame.display = 1
                        put(m.Message(video_frame=frame))
                        display_phase = "external"
                    elif display_phase == "external":
                        put(m.Message(peer_info=m.PeerInfo(displays=[panel])))
                        display_phase = "unplugged"
                    elif display_phase == "restoring":
                        frame.display = 0
                        put(m.Message(video_frame=frame))
                        display_phase = "restored"
                        print("DISPLAY restored panel", flush=True)
                elif msg.misc.HasField("switch_display") and display_phase == "unplugged":
                    assert msg.misc.switch_display.display == 0
                    display_phase = "pending"
                elif msg.misc.HasField("capture_displays") and display_phase == "pending":
                    assert list(msg.misc.capture_displays.set) == [0]
                    put(m.Message(misc=m.Misc(switch_display=m.SwitchDisplay(
                        display=0, width=128, height=96))))
                    display_phase = "restoring"
        # The UI flow uses opt-in and a manual refresh to bracket a temporary input denial.
        if mode == "control" and not windows:
            if msg.misc.option.disable_clipboard == m.OptionMessage.No and clipboard_pause is None:
                clipboard_pause = "requested"
                put(m.Message(misc=m.Misc(permission_info=m.PermissionInfo(enabled=False))))
            elif clipboard_pause == "requested" and msg.misc.option.disable_clipboard == m.OptionMessage.Yes:
                clipboard_pause = "paused"
            elif clipboard_pause == "paused" and msg.misc.refresh_video:
                clipboard_pause = "finished"
                put(m.Message(misc=m.Misc(permission_info=m.PermissionInfo(enabled=True))))
                print("CLIPBOARD resumed input after opt-out", flush=True)
            if clipboard_pause in ("paused", "finished"):
                assert msg.misc.option.disable_clipboard != m.OptionMessage.No
                assert not msg.HasField("clipboard")
        if msg.misc.HasField("meetdesk_start_menu_request"):
            assert windows and mode == "control"
            request = msg.misc.meetdesk_start_menu_request
            if request == "list":
                result = {"apps": catalog}
            else:
                assert request in {app["id"] for app in catalog}
                print("LAUNCH", request, flush=True)
                result = {"launched": True}
            put(m.Message(misc=m.Misc(meetdesk_start_menu_reply=json.dumps(result))))
        if msg.HasField("pointer_device_event"):
            contact = msg.pointer_device_event.meetdesk_touch
            touches.append((contact.phase, contact.x, contact.y))
            if contact.phase == m.MeetDeskTouch.UP:
                put(m.Message(cursor_position=m.CursorPosition(x=contact.x, y=contact.y)))
        if msg.HasField("mouse_event"):
            event = msg.mouse_event
            mouse_masks.append(event.mask)
            print("MOUSE",event.mask,event.x,event.y,flush=True)
            if event.mask == 10:
                put(m.Message(cursor_position=m.CursorPosition(x=event.x,y=event.y)))
        if msg.HasField("key_event"):
            event = msg.key_event
            if event.seq == "check gestures":
                t = m.MeetDeskTouch
                assert touches == [(t.DOWN, 48, 48), (t.MOVE, 79, 48), (t.UP, 79, 48)], touches
                # Only the out-and-back trackpad drag and right click use mouse events.
                assert mouse_masks == [0, 9, 0, 0, 10, 0, 17, 18], mouse_masks
                keyboard = []
                put(m.Message(cursor_position=m.CursorPosition(x=32, y=48)))
                continue
            if keyboard is not None:
                if event.seq != "check keyboard":
                    keyboard.append(event)
                    continue
                # Right Ctrl + left Command + R. On unplug release the letter
                # first, preserving each other modifier until its own key-up.
                assert keyboard == [
                    m.KeyEvent(control_key=m.RControl, down=True),
                    m.KeyEvent(control_key=m.Meta, down=True, modifiers=[m.RControl]),
                    m.KeyEvent(chr=ord("r"), down=True, modifiers=[m.RControl, m.Meta]),
                    m.KeyEvent(chr=ord("r"), modifiers=[m.RControl, m.Meta]),
                    m.KeyEvent(control_key=m.Meta, modifiers=[m.RControl]),
                    m.KeyEvent(control_key=m.RControl),
                    m.KeyEvent(chr=ord("!"), down=True, modifiers=[m.Shift]),
                    m.KeyEvent(chr=ord("é"), down=True),
                    m.KeyEvent(seq="x\u0301", press=True),
                    m.KeyEvent(chr=ord("é")),
                    m.KeyEvent(chr=ord("!")),
                    m.KeyEvent(control_key=m.Escape, down=True, modifiers=[m.Control, m.Shift]),
                    m.KeyEvent(control_key=m.Escape),
                ], keyboard
                keyboard = None
                print("KEYBOARD verified shortcuts, layout characters and Esc routing", flush=True)
                put(m.Message(cursor_position=m.CursorPosition(x=48, y=48)))
                continue
            if event.seq and event.seq != "MeetDesk":
                assert event.seq == "远程输入测试\nMeetDesk"
            put(m.Message(cursor_position=m.CursorPosition(x=64, y=48)))
        if msg.file_action.HasField("rename"):
            edit = msg.file_action.rename
            assert edit.path == "/test/" + listed_name
            assert edit.new_name in ("renamed.txt", "test.txt")
            listed_name = edit.new_name
            print("RENAMED", listed_name, flush=True)
            put(m.Message(file_response=m.FileResponse(done=m.FileTransferDone(id=edit.id))))
        if msg.file_action.HasField("read_dir"):
            print("READ_DIR", repr(msg.file_action.read_dir.path), flush=True)
            if msg.file_action.read_dir.path == "/hidden":
                listing = m.FileDirectory(path="/hidden")
                if msg.file_action.read_dir.include_hidden:
                    listing.entries.add(name="notes.txt", is_hidden=True, size=3, entry_type=4)
                put(m.Message(file_response=m.FileResponse(dir=listing)))
                continue
            distinct_names = msg.file_action.read_dir.path == "/unicode"
            put(
                m.Message(
                    file_response=m.FileResponse(
                        dir=m.FileDirectory(
                            path="/unicode" if distinct_names else "/test",
                            entries=[
                                m.FileEntry(name=path.split("/")[-1], size=len(data), entry_type=4)
                                for path, data in unicode_files.items()
                            ] if distinct_names else [m.FileEntry(name=listed_name, size=3, entry_type=4)],
                        )
                    )
                )
            )
        if msg.file_action.HasField("cancel") and msg.file_action.cancel.id == awaiting_cancel:
            print("CANCEL DOWNLOAD", awaiting_cancel, flush=True)
            awaiting_cancel = None
            continue
        if msg.file_action.HasField("send"):
            assert awaiting_cancel is None, "failed download must be cancelled before the next request"
            i = msg.file_action.send.id
            path = msg.file_action.send.path
            if path == "/hidden/notes.txt":
                put(m.Message(file_response=m.FileResponse(error=m.FileTransferError(id=i, error="busy"))))
                continue
            if path == "/test/grew.bin":
                offsets[i] = (path, path in attempts, False)
                attempts[path] = i
                digest = m.FileTransferDigest(id=i, file_size=3, last_modified=revision)
                put(m.Message(file_response=m.FileResponse(digest=digest)))
                continue
            if path in ("/test/wrong-index.bin", "/test/broken.zst", "/test/blank.bin") and path not in attempts:
                attempts[path] = i
                if path == "/test/blank.bin":
                    put(m.Message(file_response=m.FileResponse(error=m.FileTransferError(id=i, error="  "))))
                    continue
                awaiting_cancel = i
                block = m.FileTransferBlock(id=i, file_num=int(path == "/test/wrong-index.bin"),
                                            compressed=path == "/test/broken.zst",
                                            data=b"abc")
                put(m.Message(file_response=m.FileResponse(block=block)))
                continue
            if path in ("/test/short.bin", "/test/changed.bin", "/test/pause.bin"):
                retry = path in attempts
                attempts[path] = i
                changed = retry and path == "/test/changed.bin"
                offsets[i] = (path, retry, changed)
                digest = m.FileTransferDigest(id=i, file_size=6, last_modified=revision + int(changed))
                put(m.Message(file_response=m.FileResponse(digest=digest)))
                continue
            data = unicode_files.get(path, b"abc")
            put(
                m.Message(
                    file_response=m.FileResponse(
                        block=m.FileTransferBlock(id=i, data=data)
                    )
                )
            )
            put(m.Message(file_response=m.FileResponse(done=m.FileTransferDone(id=i))))
        if msg.file_action.HasField("send_confirm"):
            confirm = msg.file_action.send_confirm
            path, retry, changed = offsets.pop(confirm.id)
            if path == "/test/grew.bin":
                # An overrun invalidates even an otherwise matching checkpoint.
                assert confirm.offset_blk == 0
                if not retry:
                    awaiting_cancel = confirm.id
                for chunk in ([b"abc"] if retry else [b"XX", b"YY"]):
                    block = m.FileTransferBlock(id=confirm.id, data=chunk)
                    put(m.Message(file_response=m.FileResponse(block=block)))
                if retry:
                    put(m.Message(file_response=m.FileResponse(done=m.FileTransferDone(id=confirm.id))))
                continue
            expected = 3 if retry and not changed else 0
            print("OFFSET", path, confirm.offset_blk, flush=True)
            assert confirm.offset_blk == expected
            content = b"XYZ789" if changed else b"abc123"
            block = m.FileTransferBlock(id=confirm.id, data=content[expected:6 if retry else 3])
            put(m.Message(file_response=m.FileResponse(block=block)))
            if retry or path != "/test/pause.bin":
                put(m.Message(file_response=m.FileResponse(done=m.FileTransferDone(id=confirm.id))))
        if msg.file_action.HasField("cancel") and msg.file_action.cancel.id == upload_id:
            assert upload_name in ("conflict.bin", "invalid.bin") and not upload
            print("CANCEL", upload_name, flush=True)
            upload_id = None
        if msg.file_action.HasField("receive"):
            assert upload_id is None, "next upload before previous completion"
            upload_id = msg.file_action.receive.id
            upload_name = msg.file_action.receive.files[0].name
            if upload_name == "reconnect.bin":
                assert msg.file_action.receive.path == "/test"
            upload.clear()
        if msg.file_response.HasField("digest"):
            assert msg.file_response.digest.id == upload_id
            confirm = m.FileTransferSendConfirmRequest(id=upload_id)
            if upload_name == "conflict.bin":
                put(m.Message(file_response=m.FileResponse(digest=m.FileTransferDigest(
                    id=upload_id, is_upload=True))))
                # A late confirm must not bypass the local overwrite prompt.
                confirm.offset_blk = 0
            elif upload_name == "invalid.bin":
                confirm.file_num = 1
                confirm.skip = True
            elif upload_name in ("same.bin", "refused.bin"):
                confirm.skip = True
            else:
                confirm.offset_blk = 0
            put(m.Message(file_action=m.FileAction(send_confirm=confirm)))
        if msg.file_response.HasField("block"):
            assert upload_name not in ("same.bin", "refused.bin", "conflict.bin", "invalid.bin")
            assert msg.file_response.block.id == upload_id
            upload.extend(msg.file_response.block.data)
        if msg.file_response.HasField("done"):
            assert msg.file_response.done.id == upload_id
            assert msg.file_response.done.file_num == 1
            expected = b"" if upload_name in ("same.bin", "refused.bin") else b"abc"
            assert upload == expected
            print("UPLOAD", upload_name, len(upload), flush=True)
            if upload_name == "refused.bin" and not rejected_upload:
                rejected_upload = True
                put(m.Message(file_response=m.FileResponse(
                    error=m.FileTransferError(id=upload_id, error="主机未确认上传"))))
            else:
                put(msg)
            upload_id = None
        if msg.terminal_action.HasField("data") and msg.terminal_action.data.data == b"\x1b[0n":
            assert msg.terminal_action.data.terminal_id == 2
            print("TERMINAL status reply on session 2", flush=True)
            put(m.Message(terminal_response=m.TerminalResponse(data=m.TerminalData(
                terminal_id=2, data=b"STATUS OK"))))
            continue
        if msg.terminal_action.HasField("data") and msg.terminal_action.data.data == b"\x03":
            reject_reconnect.add(grant["controller"])
            put(m.Message(misc=m.Misc(close_reason="测试连接中断")))
            return
        if msg.terminal_action.HasField("data"):
            pasted.append(msg.terminal_action.data.data.decode())
            if len(pasted) == 3:
                if pasted[0] == "abc":
                    assert pasted == ["abc", "abc", "\r"], repr(pasted)
                    print("TERMINAL paste, recall and enter verified", flush=True)
                else:
                    assert pasted == ["\x1b[200~测试\r粘贴\x1b[201~", "\x1b[200~发送\x1b[201~", "\r"], repr(pasted)
                put(m.Message(terminal_response=m.TerminalResponse(data=m.TerminalData(
                    terminal_id=1, data=b"\r\nPASTE OK"))))
        if msg.terminal_action.HasField("open"):
            if grant["controller"] in reject_reconnect:
                reject_reconnect.remove(grant["controller"])
                put(m.Message(misc=m.Misc(close_reason="测试重连失败")))
                return
            tid = msg.terminal_action.open.terminal_id
            put(
                m.Message(
                    terminal_response=m.TerminalResponse(
                        opened=m.TerminalOpened(terminal_id=tid, pid=42, success=True, service_id="mdterm1-fixture")
                    )
                )
            )
            put(m.Message(terminal_response=m.TerminalResponse(data=m.TerminalData(
                terminal_id=tid, data=b"Fixture terminal ready\r\n"))))
        if msg.port_forward_channel.HasField("open"):
            channel = msg.port_forward_channel.open
            # Refuse just the first local connection, then echo the next one.
            refused = channel.port == 43808 and channel.channel_id == 1
            print("CHANNEL", channel.channel_id, "refused" if refused else "open", flush=True)
            put(
                m.Message(
                    port_forward_channel=m.PortForwardChannel(
                        opened=m.PortForwardOpened(
                            channel_id=channel.channel_id,
                            success=not refused,
                            message="无法连接目标端口" if refused else "",
                            window=262144,
                        )
                    )
                )
            )
        if msg.port_forward_channel.HasField("data"):
            put(m.Message(port_forward_channel=msg.port_forward_channel))
        if msg.port_forward_channel.HasField("window_update"):
            # Echo is symmetric. Only replenish credit once the client has drained output.
            update = msg.port_forward_channel.window_update
            print("CREDIT", update.channel_id, update.add, flush=True)
            put(m.Message(port_forward_channel=msg.port_forward_channel))


threading.Thread(target=serve, args=(43782, rendezvous), daemon=True).start()


def echo(ws):
    for packet in ws:
        assert isinstance(packet, bytes)
        ws.send(packet)


wsctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
wsctx.load_cert_chain("host.pem", "host.key")
# Exercise the pinned Sunshine HTTPS exchange up to, but not including, RTSP.
class Sunshine(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    history = {}
    clients = {}

    def log_message(self, *args):
        pass  # Launch URLs contain ephemeral encryption keys.

    def do_GET(self):
        token = self.headers.get("X-MeetDesk-Session", "")
        if len(token) != 64 or token[0] not in "abcdef01":
            self.send_error(403)
            return
        case = token[0]
        url = urllib.parse.urlsplit(self.path)
        operation = url.path.lstrip("/")
        if operation == "serverinfo":
            self.history[token] = ["serverinfo"]
            self.clients[token] = {self.client_address}
            if case == "e":
                # Older helpers drop the transport after the length-delimited reply.
                self.close_connection = True
            current = {
                "a": "0", "b": "17", "c": "91", "d": "unknown",
                "e": "", "f": "0", "0": "", "1": "2147483648",
            }[case]
            fields = "<appversion>7.1.431.-1</appversion>"
            if case != "b":
                fields += "<meetdeskDesktopAppId>17</meetdeskDesktopAppId>"
            if case != "e":
                fields += f"<currentgame>{current}</currentgame>"
            if case == "f":
                fields += "<ServerCodecModeSupport>invalid</ServerCodecModeSupport>"
        elif operation == "trace":
            fields = "<calls>" + ",".join(self.history.pop(token, [])) + "</calls>"
            fields += f"<connections>{len(self.clients.pop(token))}</connections>"
        else:
            self.clients[token].add(self.client_address)
            calls = self.history.setdefault(token, [])
            if operation == "applist":
                calls.append(operation)
                fields = "<App><ID>17</ID><AppTitle>Desktop</AppTitle></App>"
            else:
                app = urllib.parse.parse_qs(url.query).get("appid", [""])[0]
                calls.append(operation + "-" + app)
                fields = "<sessionUrl0>invalid</sessionUrl0>"
        body = ('<root status_code="200">' + fields + '</root>').encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


sunshine = http.server.ThreadingHTTPServer((addr, 43785), Sunshine)
sunshine.socket = wsctx.wrap_socket(sunshine.socket, server_side=True)
threading.Thread(target=sunshine.serve_forever, daemon=True).start()
wsserver = ws_serve(echo, addr, 43784, ssl=wsctx)
threading.Thread(target=wsserver.serve_forever, daemon=True).start()
print("READY", flush=True)
serve(43783, relay)
