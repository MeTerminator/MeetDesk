"""Verify live resize and three warm resumes with a synthetic macOS display.

On Apple Silicon, run tools/build-streaming.sh sunshine (Unix Makefiles),
ios/prepare.sh and ios/native.sh iphonesimulator first. Then run
python3 tests/stream_resume/run.py <booted iOS simulator UDID>.
Add --switch after running ios/test.sh to test the mobile kernel selector
and loopback relay with an actual VP9 fallback frame and a Sunshine encoder.
Both --switch and android.py accept these environment variables:
MEETDESK_TEST_CYCLES=20 runs 20 Sunshine/RustDesk pairs (default 4, maximum 20).
MEETDESK_TEST_POINTER=1 checks portrait bars, native touch and controller packets.
MEETDESK_TEST_RATES=1 checks rate edits, cover/uncover and RTSP resume (at least two pairs).
MEETDESK_TEST_FALLBACK=1 withholds the first RustDesk keyframe after a manual switch.
MEETDESK_TEST_STALL=1 or 2 withholds video until the first or second IDR request.
MEETDESK_DEFER_RTSP_FIN=1 holds RTSP closes until control traffic starts.
MEETDESK_SPLIT_RTSP=1 fragments replies across relay messages.
MEETDESK_TRACE_RELAY=1 logs per-channel times without logging payloads.
Leave the above flags unset for normal switching measurements.

Only the test host uses the pattern source. No desktop or audio is recorded.
"""

import argparse
import json
import os
import re
from pathlib import Path
import secrets
import shlex
import shutil
import socket
import subprocess
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BUILD = ROOT / ".build/streaming/sunshine-build"


def build_host(work, switch):
    """Build the pattern source and, for a shared loopback, remap the advertised port."""
    for name in ("video.cpp", "video.h", "rtsp.cpp", "rtsp.h", "stream.cpp", "main.cpp", "input.cpp", "nvhttp.cpp", "encoder_probe.h"):
        if (BUILD.parent / "sunshine-src/src" / name).read_bytes() != (
            ROOT / "vendor/sunshine/src" / name
        ).read_bytes():
            raise RuntimeError("Rebuild Sunshine with tools/build-streaming.sh sunshine")
    subprocess.run(["cmake", "--build", BUILD, "--target", "sunshine", "-j4"], check=True)
    entries = json.loads((BUILD / "compile_commands.json").read_text())
    display, = (r for r in entries if r["file"].endswith("/macos/display.mm"))
    cmd = shlex.split(display["command"])
    obj = cmd[cmd.index("-o") + 1]
    cmd[cmd.index("-o") + 1] = work / "pattern.o"
    cmd[cmd.index(display["file"])] = HERE / "pattern.mm"
    subprocess.run(cmd, cwd=BUILD, check=True)
    link = shlex.split((BUILD / "CMakeFiles/sunshine.dir/link.txt").read_text())
    link[link.index(obj)] = work / "pattern.o"
    link.remove(obj.replace("display.mm", "microphone.mm"))
    if switch:
        # The simulator shares the host loopback. Remap both the HTTPS launch
        # URLs and the RTSP SETUP replies so UDP cannot bypass the mobile relay.
        patches = {
            "nvhttp.cpp": [("static_cast<int>(net::map_port(rtsp_stream::RTSP_SETUP_PORT))",
                            "static_cast<int>(net::map_port(rtsp_stream::RTSP_SETUP_PORT)) + 10000", 2)],
            "rtsp.cpp": [('std::format("server_port={}", static_cast<int>(port))',
                          'std::format("server_port={}", static_cast<int>(port) + 10000)', 1)],
        }
        if os.getenv("MEETDESK_TEST_RATES") == "1":
            marker = 'configuredBitrateKbps = util::from_view(args.at("x-ml-video.configuredBitrateKbps"sv));'
            patches["rtsp.cpp"].append((marker, marker + r"""
      std::fprintf(stderr, "TEST_RATES %d %d %d %lld\n", config.monitor.width, config.monitor.height,
                   config.monitor.framerate, static_cast<long long>(configuredBitrateKbps));
      std::fflush(stderr);
            """, 1))
        # Inspect the deadline at publication under the same lock as the control
        # worker. This covers the first possible read without relying on scheduling.
        marker = "session.broadcast_ref->control_server.session_change.raise(true);"
        patches["stream.cpp"] = [(marker, marker + r"""
        if (std::chrono::steady_clock::now() >= session.pingTimeout) {
          std::fprintf(stderr, "TEST_EXPIRED_PING_DEADLINE\n");
          std::fflush(stderr);
        }
        """, 1)]
        if os.getenv("MEETDESK_TEST_POINTER") == "1":
            # Advertise touch only inside the disposable host. Observe validated
            # decrypted input before the disabled OS backend, never inject it.
            patches["rtsp.cpp"].append(("(uint32_t) platf::get_capabilities()",
                                        "platf::platform_caps::pen_touch", 1))
            marker = "// Managed streams carry keyboard and mouse input"
            patches["input.cpp"] = [(marker, r"""
    if (util::endian::little(header.magic) == MULTI_CONTROLLER_MAGIC_GEN5) {
      NV_MULTI_CONTROLLER_PACKET pad {};
      std::memcpy(&pad, input_data.data(), sizeof(pad));
      std::fprintf(stderr, "TEST_PAD %d %d %d %d %d %d %d %d %d\n",
                   pad.controllerNumber, pad.activeGamepadMask, pad.buttonFlags,
                   pad.leftTrigger, pad.rightTrigger, pad.leftStickX, pad.leftStickY,
                   pad.rightStickX, pad.rightStickY);
      std::fflush(stderr);
      return;
    }
    if (util::endian::little(header.magic) == SS_TOUCH_MAGIC) {
      SS_TOUCH_PACKET packet {};
      std::memcpy(&packet, input_data.data(), sizeof(packet));
      std::fprintf(stderr, "TEST_TOUCH %u %u %.2f %.2f\n", unsigned(packet.eventType),
                   unsigned(util::endian::little(packet.pointerId)),
                   from_clamped_netfloat(packet.x, 0.f, 1.f),
                   from_clamped_netfloat(packet.y, 0.f, 1.f));
      std::fflush(stderr);
      return;
    }
    """ + marker, 1)]
        for name, edits in patches.items():
            entry, = (r for r in entries if r["file"].endswith("/src/" + name))
            source = Path(entry["file"])
            code = source.read_text()
            for original, replacement, count in edits:
                if code.count(original) != count:
                    raise RuntimeError(f"Update the fixture patch for {name}")
                code = code.replace(original, replacement)
            (work / name).write_text(code)
            cmd = shlex.split(entry["command"])
            index = cmd.index("-o") + 1
            link[link.index(cmd[index])] = work / (name + ".o")
            cmd[index] = work / (name + ".o")
            cmd[cmd.index(str(source))] = work / name
            subprocess.run([*cmd, "-iquote", source.parent, "-O0"], cwd=BUILD, check=True)
    link[link.index("-o") + 1] = work / "PatternHost"
    subprocess.run(link, cwd=BUILD, check=True)


def wait_for(check, process, seconds, description):
    deadline = time.monotonic() + seconds
    while not check():
        if process.poll() is not None:
            raise RuntimeError(f"Process exited before {description}")
        if time.monotonic() >= deadline:
            raise TimeoutError(description)
        time.sleep(.02)


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def exercise(work, test, switch):
    port = 35000 + secrets.randbelow(10000 if switch else 20000)
    token = secrets.token_hex(32)
    (work / "apps.json").write_text('{"env":{},"apps":[{"name":"Desktop"}]}')
    (work / "sunshine.conf").write_text("min_log_level = debug\nkeyboard = disabled\nmouse = disabled\ncontroller = disabled\n")
    env = dict(os.environ, MEETDESK_SUNSHINE_DATA=str(work), MEETDESK_SUNSHINE_SESSION=token,
               MEETDESK_H264_ONLY_444="1", MEETDESK_SUNSHINE_DISPLAY="1",
               MEETDESK_TOUCHSCREEN="0", MEETDESK_GAMEPAD="0")
    if os.getenv("MEETDESK_TEST_RATES") == "1":
        env.pop("MEETDESK_LIVE_500_KBPS", None)
    log = work / "host.log"
    with log.open("wb") as output:
        host = subprocess.Popen([work / "PatternHost", f"port={port}", "--meetdesk-display-stream"],
                                env=env, cwd=work, stdin=subprocess.PIPE, stdout=output,
                                stderr=subprocess.STDOUT)
    cert = work / "credentials/cacert.pem"

    def listening():
        if cert.exists():
            try:
                with socket.create_connection(("127.0.0.1", port - 5), timeout=.1):
                    return True
            except OSError:
                return False

    try:
        wait_for(listening, host, 9, "Sunshine startup")
        if switch:
            cycles = int(os.getenv("MEETDESK_TEST_CYCLES", "4"))
            if not 1 <= cycles <= 20:
                raise ValueError("MEETDESK_TEST_CYCLES must be in 1..20")
            if os.getenv("MEETDESK_TEST_RATES") == "1":
                if cycles < 2:
                    raise ValueError("Rate tests require a warm resume")
                (work / "fixture.json.rates").touch()
            (work / "fixture.json.cycles").write_text(str(cycles))
            ios = ROOT / ".build/ios"
            with subprocess.Popen(
                [ios / "test-env/bin/python", HERE / "switch_peer.py", str(port)],
                cwd=work, stdin=subprocess.PIPE, stdout=host.stdin,
                env=dict(os.environ, PYTHONPATH=str(ios))
            ) as peer:
                try:
                    peer.stdin.write(token.encode() + b"\n")
                    peer.stdin.close()
                    if test.wait(timeout=95) != 0 or peer.wait(timeout=10) != 0:
                        events = log.read_bytes()
                        if b": Ping Timeout" in events:
                            raise RuntimeError("Sunshine control worker reported a ping timeout")
                        raise RuntimeError("kernel switch test failed")
                finally:
                    stop(peer)
            if b"TEST_EXPIRED_PING_DEADLINE" in log.read_bytes():
                raise RuntimeError("Session published with an expired ping deadline")
            counts = re.findall(rb"New streaming session started .active sessions: (\d+)", log.read_bytes())
            if counts != [b"1"] * cycles:
                raise RuntimeError(f"Unexpected simultaneous session counts: {counts}")
            print((work / "fixture.json.results").read_text())
            return
        offer = work / "offer.tmp"
        offer.write_text(json.dumps(dict(port=port, token=token, certificate=cert.read_text())))
        offer.replace(work / "fixture.json")
        wait_for((work / "fixture.json.resize").exists, test, 20, "first picture")
        host.stdin.write(b"video 15 500 640 360 0 0\n")
        host.stdin.flush()
        wait_for((work / "fixture.json.pause").exists, test, 12, "explicit pause")
        start = time.monotonic()
        host.stdin.write(b"pause\n")
        host.stdin.flush()
        wait_for(lambda: b"Session ended" in log.read_bytes(), host, 2.5, "idle encoder")
        print(f"Session released in {(time.monotonic() - start) * 1000:.0f} ms")
        (work / "fixture.json.paused").touch()
        quick = work / "fixture.json.quick"
        wait_for(quick.exists, test, 20, "immediate resume")
        host.stdin.write(b"pause\n")
        host.stdin.flush()
        quick.unlink()
        wait_for((work / "fixture.json.disconnect").exists, test, 45, "three resumes")
        counts = re.findall(rb"New streaming session started .active sessions: (\d+)", log.read_bytes())
        if counts != [b"1"] * 4:
            raise RuntimeError(f"Unexpected simultaneous session counts: {counts}")
        print("One active session on launch, delayed, immediate and legacy resumes")
        host.stdin.close()
        if test.wait(timeout=75) != 0:
            raise RuntimeError("Sunshine resume test failed")
    finally:
        host.stdin.close()
        stop(host)


def main(device, switch):
    case = "testKernelSwitch" if switch else "testPatternStream"
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory).resolve()
        build_host(work, switch)
        # Append to a disposable copy so normal unit tests need no running encoder.
        (work / ".build").symlink_to(ROOT / ".build", target_is_directory=True)
        (work / "assets").symlink_to(ROOT / "assets", target_is_directory=True)
        shutil.copytree(ROOT / "ios", work / "ios", ignore=shutil.ignore_patterns("xcuserdata"))
        with (work / "ios/Tests/Integration.swift").open("a") as source:
            source.write("\n" + (HERE / ("Switch.swift" if switch else "Resume.swift")).read_text())
        if switch and os.getenv("MEETDESK_TEST_POINTER") == "1":
            # Isolate the synthetic pad from controllers exposed by the Mac on resume.
            source = work / "ios/App/Moonlight.swift"
            code = source.read_text()
            assert code.count("self.attachController()") == 1
            source.write_text(code.replace("self.attachController()", "self.attachController([])"))
        test = subprocess.Popen([
            "xcodebuild", "-quiet", "-scheme", "MeetDesk",
            "-destination", f"platform=iOS Simulator,id={device}",
            "-derivedDataPath", work / "derived", "-enableAddressSanitizer", "YES",
            f"-only-testing:MeetDeskTests/Integration/{case}",
            "-parallel-testing-enabled", "NO", "test"
        ], cwd=work / "ios", env=dict(os.environ, TEST_RUNNER_MD_PATTERN_FILE=str(work / "fixture.json")))
        try:
            wait_for((work / "fixture.json.ready").exists, test, 420, "simulator test startup")
            exercise(work, test, switch)
        finally:
            stop(test)
    print("Kernel switch checks passed." if switch else "Sunshine live resize, warm resume and disconnect checks passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", type=uuid.UUID)
    parser.add_argument("--switch", action="store_true", help="exercise the mobile kernel selector")
    args = parser.parse_args()
    main(str(args.device).upper(), args.switch)
