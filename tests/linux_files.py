"""Prepare a disposable transfer directory, then check the downloaded copy."""

import argparse
import hashlib
import json
import os
from pathlib import Path


def create(root):
    root.mkdir()
    nested = root / "多层" / "a b"
    nested.mkdir(parents=True)
    (root / "回环 test.bin").write_bytes(os.urandom(8 * 1024 * 1024))
    (root / "多层" / "empty").touch()
    (nested / "样本").write_bytes(os.urandom(4097))


def manifest(root):
    if not root.is_dir() or root.is_symlink():
        raise ValueError(f"Expected a real directory: {root}")
    files = {}
    for item in root.rglob("*"):
        if item.is_symlink():
            raise ValueError(f"Unexpected symbolic link: {item}")
        if item.is_file():
            files[item.relative_to(root).as_posix()] = hashlib.sha256(item.read_bytes()).hexdigest()
    return files


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("download", type=Path, nargs="?")
    parser.add_argument("--manifest", action="store_true",
                        help="Print the existing directory's portable SHA-256 manifest for comparison on another host")
    args = parser.parse_args()
    if args.manifest:
        if args.download is not None:
            parser.error("--manifest accepts one directory")
        print(json.dumps(manifest(args.source), sort_keys=True))
    elif args.download is None:
        create(args.source)
    else:
        if args.source.resolve() == args.download.resolve():
            parser.error("Use a separate download directory")
        original = manifest(args.source)
        received = manifest(args.download)
        if len(original) != 3 or original != received:
            raise SystemExit("File list or SHA-256 mismatch")
        print("All three relative paths and SHA-256 digests match")
