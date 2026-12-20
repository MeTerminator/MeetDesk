from contextlib import closing
from hashlib import sha256
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile


IGNORED = {".git", ".DS_Store", "target"}
ROOT = Path(__file__).resolve().parent.parent
RECIPES = {
    "client": ("rustdesk", "meetdesk"),
    "server": ("rustdesk-server", "meetdesk-server"),
}


def update_fingerprint(digest, path, name):
    mode = path.lstat().st_mode
    payload = os.fsencode(path.readlink()) if path.is_symlink() else path.read_bytes()
    digest.update(os.fsencode(name) + b"\0")
    digest.update(f"{mode:o}".encode())
    digest.update(sha256(payload).digest())


def fingerprint(source, inputs):
    digest = sha256()
    for parent, dirs, files in os.walk(source):
        directory = Path(parent)
        symlinks = [name for name in dirs if (directory / name).is_symlink()]
        dirs[:] = sorted(name for name in dirs if name not in IGNORED and name not in symlinks)
        for name in sorted(set(files + symlinks) - IGNORED):
            path = directory / name
            update_fingerprint(digest, path, f"vendor/{path.relative_to(source).as_posix()}")
    for path in inputs:
        update_fingerprint(digest, path, path.relative_to(ROOT).as_posix())
    return digest.hexdigest()


def prepare_sqlx_database(source):
    database_code = (source / "src/database.rs").read_text()
    schema = re.search(
        r'async fn create_tables\(&self\) -> ResultType<\(\)> \{\s*sqlx::query!\(\s*"([^"]+)"',
        database_code,
    )
    if schema is None:
        raise SystemExit("Cannot locate RustDesk's SQLite schema for SQLx")
    with closing(sqlite3.connect(source / "db_v2.sqlite3")) as connection:
        connection.executescript(schema[1])


def stage(role):
    source_name, staged_name = RECIPES[role]
    source = ROOT / "vendor" / source_name
    if not (source / "Cargo.toml").is_file() or not (source / "libs/hbb_common/Cargo.toml").is_file():
        raise SystemExit(f"Incomplete vendored source at {source}")

    overlay = ROOT / "tools/overlay.py"
    inputs = [Path(__file__).resolve(), overlay]
    if role == "client":
        inputs.extend(ROOT / "native" / name for name in (
            "terminal_auth.rs", "terminal_identity.rs", "host_password.rs", "host_unlock.rs",
        ))
        inputs.append(ROOT / "native/windows/helper_health.rs")
        inputs += [ROOT / "src/account_http.rs", ROOT / "native/session.rs", ROOT / "native/grant_refresh.rs", ROOT / "native/windows/start_menu.ps1", ROOT / "native/qt_session.rs", ROOT / "native/paths.rs", ROOT / "native/file_locations.rs", ROOT / "native/file_location_icons.rs", ROOT / "native/video_profile.rs", ROOT / "native/moonlight.rs", ROOT / "native/moonlight_relay.rs", ROOT / "native/sunshine.rs", ROOT / "native/sunshine_startup.rs", ROOT / "native/windows/sunshine_frames.rs", ROOT / "native/session_debug.rs", ROOT / "src/protocol.rs", ROOT / "src/streaming_paths.rs"]
    digest = fingerprint(source, inputs)

    build_root = ROOT / ".build/meetdesk"
    build_root.mkdir(parents=True, exist_ok=True)
    destination = build_root / f"{staged_name}-{digest[:20]}"
    if destination.is_dir():
        return destination

    with tempfile.TemporaryDirectory(prefix="setup-", dir=build_root) as tmp:
        prepared = Path(tmp) / staged_name
        shutil.copytree(source, prepared, symlinks=True, ignore=shutil.ignore_patterns(*IGNORED))
        if fingerprint(prepared, inputs) != digest:
            raise SystemExit("RustDesk sources changed while staging; run the build again")
        subprocess.run([sys.executable, overlay, prepared, ROOT, role], check=True)
        if role == "client":
            subprocess.run([sys.executable, "res/inline-sciter.py"], cwd=prepared, check=True)
        else:
            prepare_sqlx_database(prepared)
        # Upstream generates src/version.rs in the checkout. Mark a new snapshot so
        # Cargo reruns that build script even when CARGO_TARGET_DIR is reused.
        (prepared / "Cargo.toml").touch()
        try:
            prepared.rename(destination)
        except OSError:
            # A concurrent process may have published the same complete snapshot.
            if not destination.is_dir():
                raise
    return destination


if __name__ == "__main__":
    print(stage(sys.argv[1]))
