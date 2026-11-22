import argparse
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parent.parent


def main():
    parser = argparse.ArgumentParser(description="Build a portable MeetDesk Windows ZIP.")
    parser.add_argument("--bin", type=Path, default=ROOT / "bin")
    parser.add_argument("--streaming", type=Path)
    parser.add_argument("--output", type=Path, default=ROOT / "dist/MeetDesk-Portable-windows.zip")
    args = parser.parse_args()

    streaming = args.streaming or args.bin / "streaming"
    files = {
        name: args.bin / name for name in ("meetdesk.exe", "meetdesk-native.exe", "sciter.dll")
    }
    for path in args.bin.glob("*.dll"):
        files[path.name] = path
    for component, program in (("moonlight", "Moonlight.exe"), ("sunshine", "sunshine.exe")):
        directory = streaming / component
        if not (directory / program).is_file():
            parser.error(f"missing {directory / program}; build Windows streaming components first")
        for path in directory.rglob("*"):
            relative = path.relative_to(directory)
            if relative.parts[0].lower() in {"data", "config", "cache", "boxart", "qmlcache"}:
                continue
            if path.name.lower() == "portable.dat" or path.suffix.lower() in {".ini", ".key", ".pem", ".log"}:
                continue
            if path.is_file():
                files[f"streaming/{component}/{relative.as_posix()}"] = path
    files.update({
        "README.md": ROOT / "README.md",
        "licenses/MeetDesk.txt": ROOT / "LICENSE",
        "licenses/Moonlight.txt": ROOT / "vendor/moonlight-qt/LICENSE",
        "licenses/Sunshine.txt": ROOT / "vendor/sunshine/LICENSE",
        "licenses/Sunshine-NOTICE.txt": ROOT / "vendor/sunshine/NOTICE",
    })

    for path in files.values():
        if not path.is_file():
            parser.error(f"missing {path}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(args.output, "x", compression=ZIP_DEFLATED) as archive:
        archive.writestr("MeetDesk/portable.dat", "")
        for name, path in sorted(files.items()):
            archive.write(path, f"MeetDesk/{name}")
    print(args.output)


if __name__ == "__main__":
    main()
