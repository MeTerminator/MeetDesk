import argparse
from hashlib import sha256
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parent.parent


def package_display_driver(archive, directory):
    native = [directory / f"MeetDeskDisplay.{suffix}" for suffix in ("inf", "dll", "cat")]
    if any(path.exists() for path in native):
        for path in native:
            archive.write(path, f"MeetDesk/display-driver/{path.name}")
        return
    vendor = ROOT / "vendor/virtual-display-driver"
    bundle = vendor / "VirtualDisplayDriver-x64-25.7.23.zip"
    if sha256(bundle.read_bytes()).hexdigest() != "e24210692b442b39af763536330ce78b423f19342b7a7792c26de3944e418b3a":
        raise ValueError("Unexpected x64 display driver package")
    with ZipFile(bundle) as driver:
        for name in ("MttVDD.inf", "MttVDD.dll", "mttvdd.cat"):
            archive.writestr(f"MeetDesk/display-driver/{name}", driver.read(f"VirtualDisplayDriver/{name}"))
    archive.write(vendor / "LICENSE", "MeetDesk/licenses/VirtualDisplayDriver.txt")


def main():
    parser = argparse.ArgumentParser(description="Build a portable MeetDesk Windows ZIP.")
    parser.add_argument("--bin", type=Path, default=ROOT / "bin")
    parser.add_argument("--desktop", type=Path, help="deployed Qt frontend (default: BIN/desktop)")
    parser.add_argument("--streaming", type=Path)
    parser.add_argument("--output", type=Path, default=ROOT / "dist/MeetDesk-Portable-windows.zip")
    args = parser.parse_args()

    desktop = args.desktop or args.bin / "desktop"
    streaming = args.streaming or args.bin / "streaming"
    for name in ("MeetDesk.exe", "meetdesk-core.exe", "Qt6Widgets.dll", "qt.conf"):
        if not (desktop / name).is_file():
            parser.error(f"missing {desktop / name}; run tools/build-desktop-windows.ps1 first")
    if not any(desktop.glob("**/platforms/qwindows.dll")):
        parser.error(f"missing the Qt Windows platform plugin under {desktop}")

    files = {path.name: path for path in args.bin.glob("*.dll")}
    files["meetdesk-rustdesk.exe"] = args.bin / "meetdesk-native.exe"
    files.pop("sciter.dll", None)
    # Qt deployment writes the platform plugin path into qt.conf. Preserve that layout.
    for path in desktop.rglob("*"):
        if path.is_file():
            name = path.relative_to(desktop).as_posix()
            # Incremental installs on Windows may retain the old on-disk casing.
            files["MeetDesk.exe" if name.lower() == "meetdesk.exe" else name] = path
    for component, program in (("moonlight", "Moonlight.exe"), ("sunshine", "sunshine.exe")):
        directory = streaming / component
        if not (directory / program).is_file():
            parser.error(f"missing {directory / program}; build Windows streaming components first")
        for path in directory.rglob("*"):
            relative = path.relative_to(directory)
            # MeetDesk launches a session-scoped Sunshine process directly.
            if component == "sunshine" and (
                relative.parts[0].lower() == "scripts" or relative.as_posix().lower() == "tools/sunshinesvc.exe"
            ):
                continue
            if relative.parts[0].lower() in {"data", "config", "cache", "boxart", "qmlcache"}:
                continue
            if path.name.lower() == "portable.dat" or path.suffix.lower() in {".ini", ".key", ".pem", ".log"}:
                continue
            if path.is_file():
                if path == directory / program:
                    relative = Path(f"meetdesk-{component}.exe")
                files[f"streaming/{component}/{relative.as_posix()}"] = path
    audio_driver = args.bin / "audio-driver"
    if audio_driver.is_dir():
        for stem in ("MeetDeskSpeakers", "MeetDeskMicrophone"):
            for suffix in ("inf", "sys", "cat"):
                name = f"{stem}.{suffix}"
                files[f"audio-driver/{name}"] = audio_driver / name
        files["audio-driver/InstallAudio.exe"] = audio_driver / "InstallAudio.exe"
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
            files[f"licenses/MeetDeskAudio/{name}"] = ROOT / "native/windows/MeetDeskAudio" / name
    driver = args.bin / "display-driver"
    files.update({
        "licenses/MeetDeskDisplay.txt": ROOT / "native/windows/MeetDeskDisplay/LICENSE",
        "README.md": ROOT / "README.md",
        "licenses/MeetDesk.txt": ROOT / "LICENSE",
        "licenses/RustDesk.txt": ROOT / "vendor/rustdesk/LICENCE",
        "licenses/Moonlight.txt": ROOT / "vendor/moonlight-qt/LICENSE",
        "licenses/Sunshine.txt": ROOT / "vendor/sunshine/LICENSE",
        "licenses/Sunshine-NOTICE.txt": ROOT / "vendor/sunshine/NOTICE",
    })

    for path in files.values():
        if not path.is_file():
            parser.error(f"missing {path}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(args.output, "x", compression=ZIP_DEFLATED) as archive:
        package_display_driver(archive, driver)
        archive.writestr("MeetDesk/portable.dat", "")
        for name, path in sorted(files.items()):
            archive.write(path, f"MeetDesk/{name}")
    print(args.output)


if __name__ == "__main__":
    main()
