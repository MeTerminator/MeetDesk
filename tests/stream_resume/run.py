"""Verify live resize and three warm resumes with a synthetic macOS display.

On Apple Silicon, run tools/build-streaming.sh sunshine (Unix Makefiles),
ios/prepare.sh and ios/native.sh iphonesimulator first. Then run
python3 tests/stream_resume/run.py <booted iOS simulator UDID>.
Only the test host uses the pattern source. No desktop or audio is recorded.
"""

import json
import os
import re
from pathlib import Path
import secrets
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BUILD = ROOT / ".build/streaming/sunshine-build"


def build_host(work):
    """Reuse the production compile and link options, replacing capture only."""
    for name in ("video.cpp", "video.h", "rtsp.cpp", "rtsp.h", "stream.cpp", "main.cpp", "nvhttp.cpp", "encoder_probe.h"):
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


def exercise(work, test):
    port = 35000 + secrets.randbelow(20000)
    token = secrets.token_hex(32)
    (work / "apps.json").write_text('{"env":{},"apps":[{"name":"Desktop"}]}')
    (work / "sunshine.conf").write_text("min_log_level = debug\nkeyboard = disabled\nmouse = disabled\ncontroller = disabled\n")
    env = dict(os.environ, MEETDESK_SUNSHINE_DATA=str(work), MEETDESK_SUNSHINE_SESSION=token,
               MEETDESK_H264_ONLY_444="1", MEETDESK_SUNSHINE_DISPLAY="1",
               MEETDESK_TOUCHSCREEN="0", MEETDESK_GAMEPAD="0")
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


def main(device):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory).resolve()
        build_host(work)
        # Append to a disposable copy so normal unit tests need no running encoder.
        (work / ".build").symlink_to(ROOT / ".build", target_is_directory=True)
        (work / "assets").symlink_to(ROOT / "assets", target_is_directory=True)
        shutil.copytree(ROOT / "ios", work / "ios", ignore=shutil.ignore_patterns("xcuserdata"))
        with (work / "ios/Tests/Integration.swift").open("a") as source:
            source.write("\n" + (HERE / "Resume.swift").read_text())
        test = subprocess.Popen([
            "xcodebuild", "-quiet", "-scheme", "MeetDesk",
            "-destination", f"platform=iOS Simulator,id={device}",
            "-derivedDataPath", work / "derived", "-enableAddressSanitizer", "YES",
            "-only-testing:MeetDeskTests/Integration/testPatternStream",
            "-parallel-testing-enabled", "NO", "test"
        ], cwd=work / "ios", env=dict(os.environ, TEST_RUNNER_MD_PATTERN_FILE=str(work / "fixture.json")))
        try:
            wait_for((work / "fixture.json.ready").exists, test, 420, "simulator test startup")
            exercise(work, test)
        finally:
            stop(test)
    print("Sunshine live resize, warm resume and disconnect checks passed.")


if __name__ == "__main__":
    main(str(uuid.UUID(sys.argv[1])).upper())
