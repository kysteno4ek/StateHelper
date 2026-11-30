#!/usr/bin/env python3
"""Generate a SHA-256 manifest for the committed police data files."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

REPOSITORY = Path.cwd()
MAX_FILE_SIZE = 2 * 1024 * 1024
DATA_DIRS = ("AutoSu", "AutoTicket")


class ManifestError(Exception):
    pass


def git(*args: str) -> bytes:
    try:
        result = subprocess.run(
            ["git", "-C", str(REPOSITORY), *args],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except FileNotFoundError as exc:
        raise ManifestError("git executable was not found") from exc
    except subprocess.CalledProcessError as exc:
        detail = exc.stderr.decode("utf-8", "replace").strip()
        raise ManifestError(detail or f"git {' '.join(args)} failed") from exc
    return result.stdout


def decode_tencode(data: bytes) -> object:
    try:
        return json.loads(data.decode("utf-8-sig"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        try:
            return json.loads(data.decode("cp1251"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ManifestError(f"invalid tencode.json: {exc}") from exc


def build_manifest(revision: str, ten_revision: str = "origin/main") -> dict:
    commit = git("rev-parse", "--verify", f"{revision}^{{commit}}").decode("ascii").strip()
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ManifestError(f"unexpected commit id: {commit!r}")

    tracked = git("ls-tree", "-r", "--name-only", "-z", commit, "--", "data/AutoSu", "data/AutoTicket")
    manifest_files: dict[str, dict] = {name: {} for name in DATA_DIRS}
    found_dirs = set()
    for raw_path in tracked.split(b"\0"):
        if not raw_path:
            continue
        try:
            path = raw_path.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ManifestError("tracked data path is not UTF-8") from exc
        parts = path.split("/")
        if len(parts) != 3 or parts[0] != "data" or parts[1] not in manifest_files:
            continue
        folder, filename = parts[1], parts[2]
        if not filename.endswith(".json"):
            continue
        stem = filename[:-5]
        if not re.fullmatch(r"[A-Za-z]+", stem):
            raise ManifestError(f"invalid server filename: {path}")
        found_dirs.add(folder)
        data = git("show", f"{commit}:{path}")
        if len(data) > MAX_FILE_SIZE:
            raise ManifestError(f"{path} exceeds the 2 MiB limit")
        try:
            chapters = json.loads(data.decode("utf-8-sig"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ManifestError(f"invalid UTF-8 JSON in {path}: {exc}") from exc
        if not isinstance(chapters, list) or not chapters or any(not isinstance(ch, dict) or not isinstance(ch.get('chapter'), list) for ch in chapters):
            raise ManifestError(f"invalid Police database structure: {path}")
        manifest_files[folder][stem] = {
            "sha256": hashlib.sha256(data).hexdigest(),
            "size": len(data),
        }

    missing = sorted(set(DATA_DIRS) - found_dirs)
    if missing:
        raise ManifestError("no tracked JSON files found in: " + ", ".join(missing))
    ten_commit = git("rev-parse", "--verify", f"{ten_revision}^{{commit}}").decode("ascii").strip()
    if not re.fullmatch(r"[0-9a-f]{40}", ten_commit):
        raise ManifestError(f"unexpected tencode commit id: {ten_commit!r}")
    ten_data = git("show", f"{ten_commit}:data/tencode.json")
    if not ten_data or len(ten_data) > MAX_FILE_SIZE:
        raise ManifestError('tencode.json is empty or exceeds 2 MiB')
    tencode = decode_tencode(ten_data)
    if not isinstance(tencode, dict) or not tencode:
        raise ManifestError("invalid tencode.json: expected a nonempty object of groups")
    for group, codes in tencode.items():
        if not isinstance(group, str) or not group:
            raise ManifestError('invalid tencode.json group name')
        if not isinstance(codes, dict) or not codes:
            raise ManifestError(f"invalid tencode.json group {group!r}: expected a nonempty object")
        for code, label in codes.items():
            if not isinstance(code, str) or not code or not isinstance(label, str) or not label.strip():
                raise ManifestError(f"invalid tencode.json label for {group!r}/{code!r}")

    return {
        "schema": 1,
        "revision": commit,
        "files": manifest_files,
        "shared": {"tencode": {
            "revision": ten_commit,
            "size": len(ten_data),
            "sha256": hashlib.sha256(ten_data).hexdigest(),
        }},
    }


def main() -> int:
    global REPOSITORY
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision", nargs="?", default="HEAD", help="git revision to read (default: HEAD)")
    parser.add_argument("--ten-revision", default="origin/main", help="git revision containing data/tencode.json (default: origin/main)")
    parser.add_argument('--repo', type=Path, default=REPOSITORY, help='git checkout path')
    parser.add_argument(
        "-o", "--output",
        type=Path,
        default=Path(__file__).resolve().parent / "police-manifest.json",
        help="manifest destination (default: police-auto-update/police-manifest.json)",
    )
    args = parser.parse_args()
    REPOSITORY = args.repo

    try:
        manifest = build_manifest(args.revision, args.ten_revision)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(manifest, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf-8", newline="\n")
    except (ManifestError, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    counts = {name: len(manifest["files"][name]) for name in DATA_DIRS}
    print(f"Wrote {args.output} for {manifest['revision']} (AutoSu: {counts['AutoSu']}, AutoTicket: {counts['AutoTicket']})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
