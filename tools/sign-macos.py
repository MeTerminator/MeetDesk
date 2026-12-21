#!/usr/bin/env python3
"""Finish a local MeetDesk bundle or a trusted macOS Actions staging image."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = "com.meetdesk.client"
# Keep these IDs independent of executable UUIDs, filenames and release numbers.
TARGETS = {
    "Contents/MacOS/meetdesk-core": BUNDLE + ".core",
    "Contents/MacOS/meetdesk-native": BUNDLE + ".native",
    "Contents/Helpers/Moonlight.app": "com.moonlight-stream.Moonlight",
    "Contents/Helpers/Sunshine.app": "dev.lizardbyte.app.Sunshine",
    ".": BUNDLE,
}


def output(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def identity():
    selected = os.environ.get("MACOS_CODESIGN_IDENTITY", "")
    if selected == "-":
        return "-", None
    pinned = subprocess.run(["git", "-C", ROOT, "config", "--local", "--get",
                             "meetdesk.macosTeamID"], text=True, capture_output=True).stdout.strip()
    team = os.environ.get("MACOS_TEAM_ID") or pinned
    if pinned and team != pinned:
        raise SystemExit("MACOS_TEAM_ID differs from the pinned meetdesk.macosTeamID")
    if not team and not selected:
        raise SystemExit("Select the release team with MACOS_TEAM_ID. "
                         "For a test build only, set MACOS_CODESIGN_IDENTITY=-")
    certificates = output("/usr/bin/security", "find-identity", "-v", "-p", "codesigning")
    found = set()
    for sha, name, owner in re.findall(
            r'([0-9A-F]{40}) "(Developer ID Application: .+? \(([A-Z0-9]{10})\))"', certificates):
        if team and owner != team:
            continue
        if not selected or selected == name or selected.upper() == sha:
            found.add((sha, owner))
    if len(found) != 1:
        raise SystemExit("Expected one valid Developer ID Application certificate for this team. "
                         "Select its fingerprint with MACOS_CODESIGN_IDENTITY.")
    return found.pop()


def sign(app, signer, team, *, timestamp):
    for path, identifier in TARGETS.items():
        item = app / path
        if item.is_symlink():
            raise SystemExit(f"Unexpected symlink at signing target: {item}")
        if item.is_dir():
            info = plistlib.loads((item / "Contents/Info.plist").read_bytes())
            if info["CFBundleIdentifier"] != identifier:
                raise SystemExit(f"Unexpected bundle identifier for {item}")
        elif not item.is_file():
            raise SystemExit(f"Missing signing target: {item}")
    args = ["/usr/bin/codesign", "--force", "--sign", signer]
    if team:
        args.extend(["--options", "runtime", timestamp])
    # Dependencies first, including Moonlight's QML plugins. Never force-sign
    # recursively: only the processes that use audio input need that entitlement.
    for folder, dirs, files in os.walk(app, topdown=False):
        for name in files + dirs:
            item = Path(folder) / name
            if not item.is_symlink() and item.suffix in (".dylib", ".framework"):
                subprocess.run([*args, item], check=True)
    for path, identifier in TARGETS.items():
        item = app / path
        options = ["--identifier", identifier]
        if team and (path == "." or item.name in ("meetdesk-native", "Sunshine.app")):
            options.extend(["--entitlements", ROOT / "vendor/sunshine/src_assets/macos/entitlements.plist"])
        subprocess.run([*args, *options, item], check=True)
    verify(app, team)


def verify(app, team):
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", app], check=True)
    for path, identifier in TARGETS.items():
        item = app / path
        info = output("/usr/bin/codesign", "-dvr-", item)
        if f"Identifier={identifier}" not in info.splitlines():
            raise SystemExit(f"Unexpected signing identifier: {item}")
        if team:
            # Check the actual designated requirement used by macOS privacy
            # controls. A cdhash-only signature would break at the next update.
            dr = next((s for s in info.splitlines() if "designated =>" in s), "")
            if ("cdhash" in dr or f'identifier "{identifier}"' not in dr
                    or "anchor apple generic" not in dr or team not in dr
                    or "1.2.840.113635.100.6.1.13" not in dr
                    or f"TeamIdentifier={team}" not in info.splitlines()):
                raise SystemExit(f"Unexpected Developer ID requirement for {item}: {dr}")


def from_dmg(source, expected, work):
    with source.open("rb") as f:
        digest = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != expected:
        raise SystemExit("Staging DMG SHA-256 mismatch")
    mount = work / "mount"
    mount.mkdir()
    subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, source],
                   check=True, stdout=subprocess.DEVNULL)
    try:
        app = mount / "MeetDesk.app"
        if app.is_symlink() or not app.is_dir():
            raise SystemExit("Expected MeetDesk.app in the staging image")
        for p in app.rglob("*"):
            if p.is_symlink() and (p.readlink().is_absolute() or app not in p.resolve().parents):
                raise SystemExit(f"Unexpected symlink in staging image: {p}")
        subprocess.run(["ditto", app, work / "MeetDesk.app"], check=True)
    finally:
        subprocess.run(["hdiutil", "detach", mount], check=True)
    app = work / "MeetDesk.app"
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", app], check=True)
    return app


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--check-identity", action="store_true",
                        help="check certificate selection before assembling the bundle")
    source.add_argument("--app", type=Path, help="sign a local staged MeetDesk.app in place")
    source.add_argument("--dmg", type=Path, help="finish an Actions build without recompiling")
    parser.add_argument("--sha256", help="expected SHA-256 of the staging DMG")
    parser.add_argument("--local-only", action="store_true",
                        help="use Developer ID without contacting the timestamp service, for local use only")
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    args = parser.parse_args()
    if bool(args.dmg) != bool(args.sha256):
        parser.error("provide --dmg and --sha256 together")
    signer, team = identity()
    if (args.dmg or args.local_only) and not team:
        parser.error("finishing a staging image or local-only build requires a Developer ID")
    if args.check_identity:
        print(f"Developer ID team {team}" if team else "Ad hoc staging build")
        return
    timestamp = "--timestamp=none" if args.local_only else "--timestamp"
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.resolve()) as td:
        work = Path(td)
        app = args.app or from_dmg(args.dmg, args.sha256, work)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        version = info["CFBundleShortVersionString"]
        arch = output("lipo", "-archs", app / "Contents/MacOS/MeetDesk").replace(" ", "-")
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){2}", version) or not re.fullmatch(r"[a-zA-Z0-9_-]+", arch):
            raise SystemExit("Invalid version or architecture")
        suffix = "-local" if args.local_only else ("" if team else "-adhoc")
        name = f"MeetDesk-{version}-macos-{arch}{suffix}.dmg"
        image = work / name
        final = args.output / name
        if args.dmg and args.dmg.resolve() == final.resolve():
            raise SystemExit("Choose a separate output directory for the signed image")
        sign(app, signer, team, timestamp=timestamp)
        stage = work / "stage"
        stage.mkdir()
        subprocess.run(["ditto", app, stage / "MeetDesk.app"], check=True)
        (stage / "Applications").symlink_to("/Applications")
        subprocess.run(["hdiutil", "create", "-volname", f"MeetDesk {version}", "-srcfolder",
                        stage, "-format", "UDZO", image], check=True)
        if team:
            subprocess.run(["/usr/bin/codesign", "--sign", signer, timestamp, image], check=True)
            subprocess.run(["/usr/bin/codesign", "--verify", image], check=True)
        else:
            print("Ad hoc staging build only. Do not distribute as an update.")
        image.replace(final)
        print(f"DMG image: {final}")


if __name__ == "__main__":
    main()
