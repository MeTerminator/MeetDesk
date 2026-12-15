"""Run after ios/test.sh and Android assembleDebug on an authorized ARM64 device.

Use the macOS PatternHost prerequisites from run.py, JDK 21 and Android SDK 36.
MEETDESK_TEST_CODEC_CHANGE=1 exercises a stale AVC hint before VP9 fallback.
ANDROID_SERIAL selects the adb target. This test installs only an isolated
instrumentation APK and removes it and the USB port mapping on exit.
"""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

from run import HERE, ROOT, build_host, exercise, stop

PACKAGE = "com.meetdesk.testswitch"
SDK = Path(os.environ.get("ANDROID_HOME", Path.home() / "Library/Android/sdk"))
TOOLS = SDK / "build-tools/36.0.0"
ADB = SDK / "platform-tools/adb"


def adb(*args):
    return subprocess.check_output([ADB, *args], text=True, timeout=90).strip()


def build_android(work):
    build = ROOT / "android/build"
    jar = SDK / "platforms/android-36/android.jar"
    classes = build / "intermediates/javac/debug/compileDebugJavaWithJavac/classes"
    gradle = Path(os.environ.get("GRADLE_USER_HOME", Path.home() / ".gradle"))
    proto = next((gradle / "caches/modules-2/files-2.1/com.google.protobuf/protobuf-javalite").glob(
        "3.25.5/*/protobuf-javalite-3.25.5.jar"))
    dex = work / "dex"
    dex.mkdir()
    subprocess.run(["javac", "--release", "8", "-cp", f"{classes}:{jar}:{proto}",
                    HERE / "KernelSwitch.java", "-d", work], check=True)
    subprocess.run([TOOLS / "d8", "--lib", jar, "--min-api", "26", "--output", dex,
                    *work.glob("com/meetdesk/mobile/KernelSwitch*.class")], check=True)
    manifest = work / "AndroidManifest.xml"
    manifest.write_text(f'''<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{PACKAGE}">
<uses-sdk android:minSdkVersion="26" android:targetSdkVersion="36"/>
<uses-permission android:name="android.permission.INTERNET"/>
<application android:label="MeetDesk Switch Test" android:testOnly="true"/>
<instrumentation android:name="com.meetdesk.mobile.KernelSwitch" android:targetPackage="{PACKAGE}"/>
</manifest>''')
    subprocess.run([TOOLS / "aapt", "package", "-M", manifest, "-I", jar, "-F", work / "base.apk"], check=True)
    with zipfile.ZipFile(build / "outputs/apk/debug/MeetDesk-debug.apk") as source, \
            zipfile.ZipFile(work / "base.apk", "a") as out:
        files = [name for name in source.namelist() if re.fullmatch(r"classes\d*\.dex", name)]
        for name in files + ["lib/arm64-v8a/libmeetdesk_stream.so"]:
            out.writestr(name, source.read(name))
        out.write(dex / "classes.dex", f"classes{len(files) + 1}.dex")
    subprocess.run([TOOLS / "zipalign", "4", work / "base.apk", work / "aligned.apk"], check=True)
    subprocess.run([TOOLS / "apksigner", "sign", "--ks", Path.home() / ".android/debug.keystore",
                    "--ks-pass", "pass:android", "--out", work / "test.apk", work / "aligned.apk"], check=True)


def instrument(work):
    import time
    deadline = time.monotonic() + 25
    while not (work / "fixture.json").exists():
        if time.monotonic() > deadline:
            raise TimeoutError("waiting for the loopback peer")
        time.sleep(.02)
    cycles = int((work / "fixture.json.cycles").read_text())
    remote = int((work / "fixture.json").read_text())
    port = int(adb("reverse", "tcp:0", f"tcp:{remote}"))
    try:
        output = adb("shell", "am", "instrument", "-w", "-e", "port", str(port),
                     "-e", "pointer", "1" if (work / "fixture.json.pointer").exists() else "0",
                     "-e", "stall", "1" if (work / "fixture.json.stall").exists() else "0",
                     "-e", "rates", "1" if (work / "fixture.json.rates").exists() else "0",
                     "-e", "cycles", str(cycles),
                     "-e", "changeCodec", os.getenv("MEETDESK_TEST_CODEC_CHANGE", "0"),
                     PACKAGE + "/com.meetdesk.mobile.KernelSwitch")
        if "INSTRUMENTATION_RESULT: PASS=" not in output or output.count("Switch ") != cycles * 2:
            raise RuntimeError(output)
        results = output.split("PASS=", 1)[1].split("INSTRUMENTATION_CODE:", 1)[0]
        (work / "fixture.json.results").write_text(results.strip())
    finally:
        adb("reverse", "--remove", f"tcp:{port}")


def main():
    if "package:" + PACKAGE in adb("shell", "pm", "list", "packages", PACKAGE).splitlines():
        raise RuntimeError("Test package already installed")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp).resolve()
        build_android(work)
        build_host(work, True)
        adb("install", "-t", work / "test.apk")
        try:
            test = subprocess.Popen([sys.executable, __file__, "--instrument", str(work)])
            try:
                exercise(work, test, True)
            finally:
                stop(test)
        finally:
            adb("uninstall", PACKAGE)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--instrument"]:
        instrument(Path(sys.argv[2]))
    else:
        main()
