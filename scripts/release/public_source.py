#!/usr/bin/env python3
"""Assemble and verify the local public source candidate without Git metadata."""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import ssl
import stat
import struct
import sys
import tempfile
import zlib

MANIFEST = "scripts/release/public-source-manifest.tsv"
RECEIPT = "SOURCE_SNAPSHOT.json"
FILE_LIMIT = 8 * 1024 * 1024
SNAPSHOT_LIMIT = 64 * 1024 * 1024
BLOCKED_DIRS = {
    ".agents", ".aws", ".build", ".codex", ".ds_store", ".git", ".ssh", "__pycache__",
    "artifacts", "build", "captures", "deriveddata", "dist", "evidence", "logs",
    "node_modules", "results", "screenshots", "testresults", "verification",
}
BLOCKED_SUFFIXES = {
    ".a", ".app", ".bin", ".dmg", ".dylib", ".exe", ".gcode", ".ipa", ".jks", ".key",
    ".keychain", ".log", ".mobileprovision", ".mov", ".mp4", ".p12", ".p8", ".pfx",
    ".sqlite", ".xcarchive", ".xcframework", ".zip",
}
TEXT_CHECKS = {
    "private PEM material": rb"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----\s*(?:[A-Za-z0-9+/]{32,}={0,2})|-----END (?:[A-Z0-9 ]+ )?PRIVATE KEY-----",
    "provider token literal": rb"(?<![A-Z0-9])(?:[A]KIA[A-Z0-9]{16}|[A]SIA[A-Z0-9]{16}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|xox[baprs]-[A-Za-z0-9-]{15,}|sk-(?:proj-|live-)[A-Za-z0-9_-]{20,})",
    "Cloudflare account or zone identifier": rb"""(?im)["']?(?:account_id|zone_id|cloudflare_account_id|cloudflare_zone_id)["']?\s*[:=]\s*["']?[0-9a-f]{32}\b""",
    "deployed relay URL": rb"(?i)https?://[a-z0-9][a-z0-9.-]+\.(?:workers\.dev|trycloudflare\.com)\b",
    "deployed relay hostname": (
        rb"(?i)(?<![a-z0-9.-])(?!(?:fixture\.account|synthetic-fixture\.example)\.workers\.dev\b)"
        rb"[a-z0-9][a-z0-9.-]+\.(?:workers\.dev|trycloudflare\.com)\b"
    ),
    "user or SSD path": rb"(?i)/(?:Users/[a-z0-9._-]+/|Volumes/Codex[ ]+SSD/)",
    "private file URI": rb"(?i)file:///(?:Users|Volumes|private/var/folders)/",
    "Apple signing team literal": rb"""(?im)["']?(?:DEVELOPMENT_TEAM|team[_-]?id|teamIdentifier)["']?\s*[:=]\s*["']?[A-Z0-9]{10}\b""",
    "token in URL": rb"(?i)https?://[^/\s@]+:[^/\s@]+@[^/\s@]+",
    "APNs or device token literal": rb"""(?im)["']?(?:apns[_-]?token|device[_-]?token)["']?\s*[:=]\s*["']?[0-9a-f]{64}\b""",
}
REVIEW_CHECKS = {
    "non-loopback private IPv4": rb"(?<![.\d])(?:192\.168|10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}(?![.\d])",
    "credential-shaped assignment": rb"""(?im)["']?(?:api[_-]?key|auth[_-]?token|access[_-]?code|printer[_-]?password|relay[_-]?secret|client[_-]?secret|cloudflare[_-]?(?:api[_-]?)?token|bambu[_-]?token)["']?[ \t]*[:=][ \t]{0,8}["'][a-zA-Z0-9_./+=-]{8,160}["']""",
    "bearer-shaped literal": rb"(?i)\bBearer[ ]+[a-z0-9_.-]{24,}\b",
    "email-shaped address": rb"(?i)\b[a-z0-9][a-z0-9.+_-]*@[a-z0-9-]+(?:\.[a-z0-9-]+)+\b",
    "hardware-identifier-shaped literal": rb"(?<![a-zA-Z0-9])0[0-9A-Z]{14}(?![a-zA-Z0-9])",
}
TEXT_CHECKS = {label: re.compile(pattern) for label, pattern in TEXT_CHECKS.items()}
REVIEW_CHECKS = {label: re.compile(pattern) for label, pattern in REVIEW_CHECKS.items()}
SYNTHETIC_CAMERA_FRAME = "controller/server/tests/fixtures/camera-frame.jpg"
BINARY_KINDS = {".3mf": "fixture", ".cer": "certificate", ".der": "certificate",
                ".jpg": "fixture-jpeg", ".png": "png"}
PNG_SIGNATURE = bytes.fromhex("89504e470d0a1a0a")
PNG_KEEP = {b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"sRGB", b"pHYs", b"gAMA", b"cHRM"}
PNG_STRIP = {b"eXIf", b"iTXt", b"tEXt", b"zTXt", b"tIME"}
HEX64 = re.compile(r"[0-9a-f]{64}")


class SourceError(RuntimeError):
    """A release input or snapshot failed validation."""


@dataclass(frozen=True)
class Entry:
    path: PurePosixPath
    mode: int
    kind: str
    digest: str | None


def file_digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def validate_path(raw: str) -> PurePosixPath:
    relative = PurePosixPath(raw)
    parts = relative.parts
    if (not parts or relative.is_absolute() or str(relative) != raw or "\\" in raw
            or any(ord(character) < 32 for character in raw)
            or any(part.casefold() in BLOCKED_DIRS or part == ".." or part.casefold().startswith(".env")
                   or PurePosixPath(part).suffix.casefold() in BLOCKED_SUFFIXES for part in parts)):
        raise SourceError("Manifest contains a forbidden or non-canonical path")
    return relative


def parse_manifest(data: bytes) -> list[Entry]:
    entries = []
    seen = set()
    for line in data.decode("utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) not in {3, 4}:
            raise SourceError("Malformed manifest record")
        mode, kind, path = fields[:3]
        digest = fields[3] if len(fields) == 4 else None
        relative = validate_path(path)
        expected_kind = BINARY_KINDS.get(relative.suffix.casefold(), "text")
        allowed_kind = kind == expected_kind or (kind == "reviewed-text" and expected_kind == "text")
        if kind == "fixture-jpeg" and path != SYNTHETIC_CAMERA_FRAME:
            allowed_kind = False
        if (path.casefold() in seen or mode not in {"0644", "0755"} or not allowed_kind
                or (digest is None) != (kind == "text") or (digest and not HEX64.fullmatch(digest))
                or (kind in BINARY_KINDS.values() and mode != "0644") or path == RECEIPT):
            raise SourceError("Manifest contains a duplicate path or invalid file rule")
        seen.add(path.casefold())
        entries.append(Entry(relative, int(mode, 8), kind, digest))
    if not entries or PurePosixPath(MANIFEST) not in {entry.path for entry in entries}:
        raise SourceError("Public source manifest must list itself")
    if [str(entry.path) for entry in entries] != sorted(str(entry.path) for entry in entries):
        raise SourceError("Public source manifest must be sorted")
    return entries


def read_regular(root: Path, entry: PurePosixPath) -> bytes:
    """Read a bounded regular file while rejecting symlinks at every level."""
    directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for part in entry.parts[:-1]:
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = child
        fd = os.open(entry.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=directory)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size > FILE_LIMIT:
                raise SourceError(f"Invalid input file type or size in {entry}")
            contents = stream.read(FILE_LIMIT + 1)
        if len(contents) > FILE_LIMIT:
            raise SourceError(f"Input exceeds file size limit in {entry}")
        return contents
    except OSError:
        raise SourceError(f"Missing, linked, or inaccessible file in {entry}") from None
    finally:
        os.close(directory)


def clean_png(data: bytes, path: PurePosixPath) -> bytes:
    """Retain only image and rendering chunks in a reviewed PNG."""
    if not data.startswith(PNG_SIGNATURE):
        raise SourceError(f"Invalid PNG format in {path}")
    offset = len(PNG_SIGNATURE)
    output = bytearray(PNG_SIGNATURE)
    while offset + 12 <= len(data):
        length, kind = struct.unpack_from(">I4s", data, offset)
        end = offset + 12 + length
        chunk = data[offset + 4:end - 4]
        if (end > len(data) or zlib.crc32(chunk) != int.from_bytes(data[end - 4:end], "big")
                or (kind not in PNG_KEEP and kind not in PNG_STRIP)):
            raise SourceError(f"Unexpected or corrupt PNG chunk in {path}")
        if kind in PNG_KEEP:
            output.extend(data[offset:end])
        if kind == b"IEND" and length == 0 and end == len(data):
            return bytes(output)
        offset = end
    raise SourceError(f"Invalid PNG ending in {path}")


def check_certificate(data: bytes, path: PurePosixPath) -> None:
    pem = re.compile(rb"-----BEGIN CERTIFICATE-----\s+[A-Za-z0-9+/=\r\n]+-----END CERTIFICATE-----")
    try:
        certificates = [data]
        if data.lstrip().startswith(b"-----BEGIN CERTIFICATE-----"):
            if pem.sub(b"", data).strip():
                raise ValueError
            certificates = [ssl.PEM_cert_to_DER_cert(item.decode("ascii")) for item in pem.findall(data)]
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        for certificate in certificates:
            if len(certificate) < 2 or certificate[0] != 0x30:
                raise ValueError
            length = certificate[1]
            header_size = 2
            if length >= 0x80:
                length_size = length - 0x80
                if not 1 <= length_size <= 4 or len(certificate) < 2 + length_size:
                    raise ValueError
                header_size += length_size
                length = int.from_bytes(certificate[2:header_size], "big")
            if len(certificate) != header_size + length:
                raise ValueError
            context.load_verify_locations(cadata=certificate)
    except (ssl.SSLError, ValueError):
        raise SourceError(f"Expected only X.509 certificate material in {path}") from None


def screen(entry: Entry, data: bytes) -> bytes:
    if entry.kind == "png":
        data = clean_png(data, entry.path)
    if entry.digest is not None and file_digest(data) != entry.digest:
        raise SourceError(f"Reviewed fingerprint changed in {entry.path}")
    if entry.kind == "certificate":
        check_certificate(data, entry.path)
    if entry.kind == "fixture-jpeg":
        forbidden = (bytes((255, marker)) for marker in (*range(0xe0, 0xf0), 0xfe))
        if (not data.startswith(bytes.fromhex("ffd8")) or not data.endswith(bytes.fromhex("ffd9"))
                or any(marker in data for marker in forbidden)):
            raise SourceError(f"Invalid or metadata-bearing JPEG fixture in {entry.path}")
    if entry.kind not in {"text", "reviewed-text"}:
        return data
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        raise SourceError(f"Non-UTF-8 source in {entry.path}") from None
    if b"\0" in data:
        raise SourceError(f"Unexpected binary data in {entry.path}")
    for label, pattern in TEXT_CHECKS.items():
        if pattern.search(data):
            raise SourceError(f"{label} in {entry.path}")
    if entry.kind == "text":
        for label, pattern in REVIEW_CHECKS.items():
            if pattern.search(data):
                raise SourceError(f"{label} needs review in {entry.path}")
    return data


def selected_files(source: Path) -> tuple[bytes, list[Entry], list[bytes]]:
    manifest = read_regular(source, PurePosixPath(MANIFEST))
    entries = parse_manifest(manifest)
    contents = []
    total = 0
    for entry in entries:
        raw = manifest if str(entry.path) == MANIFEST else read_regular(source, entry.path)
        data = screen(entry, raw)
        total += len(data)
        if total > SNAPSHOT_LIMIT:
            raise SourceError("Public source candidate exceeds total size limit")
        contents.append(data)
    return manifest, entries, contents


def receipt_bytes(manifest: bytes, entries: list[Entry], contents: list[bytes]) -> bytes:
    files = {str(entry.path): file_digest(data) for entry, data in zip(entries, contents)}
    receipt = {
        "schema_version": 1,
        "manifest_sha256": file_digest(manifest),
        "files": files,
    }
    return (json.dumps(receipt, indent=2, sort_keys=True) + "\n").encode("utf-8")


def verify(snapshot: Path) -> tuple[int, int, str]:
    manifest, entries, contents = selected_files(snapshot)
    expected = {str(entry.path): (entry.mode, data) for entry, data in zip(entries, contents)}
    receipt = receipt_bytes(manifest, entries, contents)
    expected[RECEIPT] = (0o644, receipt)
    expected_dirs = {str(parent) for entry in expected for parent in PurePosixPath(entry).parents}
    found = set()
    for current, directories, files in os.walk(snapshot, followlinks=False):
        for name in directories:
            directory = Path(current) / name
            if directory.is_symlink() or directory.relative_to(snapshot).as_posix() not in expected_dirs:
                raise SourceError("Snapshot contains an unexpected directory or symlink")
        for name in files:
            path = Path(current) / name
            relative = path.relative_to(snapshot).as_posix()
            if relative not in expected:
                raise SourceError("Snapshot contains an unexpected file")
            mode, data = expected[relative]
            if (stat.S_IMODE(path.lstat().st_mode) != mode
                    or read_regular(snapshot, PurePosixPath(relative)) != data):
                raise SourceError(f"Snapshot bytes or mode differ in {relative}")
            found.add(relative)
    if found != set(expected):
        raise SourceError("Snapshot is incomplete")
    return len(entries), sum(map(len, contents)), file_digest(receipt)


def has_git_ancestry(path: Path) -> bool:
    for parent in (path, *path.parents):
        metadata = parent / ".git"
        if metadata.exists() or metadata.is_symlink():
            return True
    return False


def export(source: Path, destination: Path) -> tuple[int, int, str]:
    if destination.exists() or destination.is_symlink():
        raise SourceError("Output path already exists")
    if destination.is_relative_to(source):
        raise SourceError("Output path must be outside the source tree")
    if has_git_ancestry(destination):
        raise SourceError("Output path must be outside existing Git checkouts")
    manifest, entries, contents = selected_files(source)
    with tempfile.TemporaryDirectory(prefix=".polyform-source-", dir=destination.parent) as temporary:
        stage = Path(temporary)
        for entry, data in zip(entries, contents):
            target = stage / entry.path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
            target.chmod(entry.mode)
        target = stage / RECEIPT
        target.write_bytes(receipt_bytes(manifest, entries, contents))
        target.chmod(0o644)
        result = verify(stage)
        # Reserve the destination before moving any content, avoiding overwrite races.
        destination.mkdir(mode=0o700, exist_ok=False)
        try:
            for item in stage.iterdir():
                item.rename(destination / item.name)
        except OSError:
            shutil.rmtree(destination)
            raise
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    command = parser.add_subparsers(dest="command", required=True)
    assemble = command.add_parser("export", help="Create a new local source directory")
    assemble.add_argument("destination", type=Path)
    assemble.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[2])
    check = command.add_parser("verify", help="Verify a previously exported directory")
    check.add_argument("snapshot", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "export":
            destination = args.destination.parent.resolve(strict=True) / args.destination.name
            count, size, digest = export(args.source.resolve(strict=True), destination)
        else:
            if args.snapshot.is_symlink():
                raise SourceError("Snapshot root must be a directory")
            count, size, digest = verify(args.snapshot.resolve(strict=True))
    except (OSError, UnicodeError, SourceError) as error:
        print(f"Public source candidate validation failed. {error}", file=sys.stderr)
        return 1
    print(f"Local source candidate verified. {count} files, {size} bytes. Receipt SHA-256 {digest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
