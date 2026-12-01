#!/usr/bin/env python3
"""Scan a ZIP, IPA or packaged app payload for known private build paths and PEM keys."""
import argparse
from pathlib import Path
import re
import sys
import zipfile

CHUNK = 1 << 20
MAX_BYTES = 2 << 30
PEM = re.compile(rb"-----BEGIN (RSA |EC |OPENSSH |ENCRYPTED |)PRIVATE KEY-----\s+"
                 rb"[A-Za-z0-9+/=\s]{40,32768}-----END \1PRIVATE KEY-----")


def scan(archive, prefixes):
    prefixes = {variant for p in prefixes if p and p not in ("/", "\\")
                for variant in (p, p.replace("\\", "/"), p.replace("/", "\\"))}
    needles = {p.encode(encoding) for p in prefixes
               for encoding in ("utf-8", "utf-16-le", "utf-16-be")}
    overlap = max(33000, max(map(len, needles), default=0))
    problems = []
    with zipfile.ZipFile(archive) as zipped:
        members = [member for member in zipped.infolist() if not member.is_dir()]
        if not members or sum(member.file_size for member in members) > MAX_BYTES:
            raise ValueError("Empty or oversized archive")
        if len({m.filename for m in members}) != len(members):
            raise ValueError("Duplicate archive member")
        for index, member in enumerate(members):
            path_found = any(prefix in member.filename for prefix in prefixes if prefix)
            key_found = False
            tail = b""
            with zipped.open(member) as stream:
                while chunk := stream.read(CHUNK):
                    data = tail + chunk
                    if not path_found:
                        path_found = any(item in data for item in needles)
                    if not key_found:
                        key_found = bool(PEM.search(data))
                    tail = data[-overlap:]
            if path_found or key_found:
                # An unsafe member's name may itself contain a private value.
                problems.append((index, path_found, key_found))
    return len(members), problems


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--forbidden-prefix", action="append", default=[],
                        help="Additional private build or staging path to scan for. May be repeated.")
    args = parser.parse_args()
    prefixes = [str(Path.home()), str(Path.cwd()), *args.forbidden_prefix]
    try:
        members, problems = scan(args.archive, prefixes)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile, NotImplementedError) as exc:
        print(f"Archive could not be checked ({type(exc).__name__}).", file=sys.stderr)
        return 2
    for index, path_found, key_found in problems:
        categories = [label for flag, label in [(path_found, "private path"), (key_found, "private key block")] if flag]
        print(f"Member {index} contains " + " and ".join(categories))
    print(f"Checked {members} files. Flagged {len(problems)}.")
    return int(bool(problems))


if __name__ == "__main__":
    raise SystemExit(main())
