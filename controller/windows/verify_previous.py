"""Authenticate the legacy uninstaller and its installed package before a branded upgrade."""
import hashlib
from pathlib import Path
import sys


# Digests from the public Windows x64 124.69 Setup and matching portable ZIP.
LEGACY_UNINSTALLER_SHA256 = "b3ffba474df0bb090be1700fa2e5a8657b1c80f57321479eb32314e1a65a0c4f"
LEGACY_MANIFEST_SHA256 = "8a5146b8ce7c8b2a51221ff6ed0a1ff169cab0b1834688e07205b3e0d93be0e6"


def matches(path, expected):
    with Path(path).open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest() == expected


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(2)
    raise SystemExit(0 if matches(sys.argv[1], LEGACY_UNINSTALLER_SHA256)
                     and matches(sys.argv[2], LEGACY_MANIFEST_SHA256) else 1)
