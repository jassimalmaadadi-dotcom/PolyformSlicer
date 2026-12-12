"""Authenticate the previous installed Windows payload before running its uninstaller."""
import csv
import hashlib
from pathlib import Path
import stat
import sys


# Matched pairs from the published Setup executables and their portable ZIPs.
PUBLISHED = {
    "124.73": ("9a3e1494b8d758c42f891790b493282166d06fd3bd529350616db4c4689d274e",
               "5460b1783b3fb9f512d96750ca001bf29709e1bd994c64fa68aa849edcdf29f7"),
    "124.69": ("b3ffba474df0bb090be1700fa2e5a8657b1c80f57321479eb32314e1a65a0c4f",
               "8a5146b8ce7c8b2a51221ff6ed0a1ff169cab0b1834688e07205b3e0d93be0e6"),
    "124.70": ("3e6459c9021e1ac8ed5da902af15eecb5e9404d0195200ca8bf7d0023c782fc4",
               "e0583f2e24455ceb3bb0ad23cf2ef7aba40eca17e65ae04b3f37b41926bbfdae"),
    "124.71": ("8bc524ea71ccb8e0a05ad8ca803fc7bf409e2d1817ac1279b8205fd7eb178800",
               "cb8271964b8b84f9d6cfc9486285da83919ea9a64ccc27e02826e12595f2d00d"),
}


def ordinary(path, directory=False):
    info = path.lstat()
    kind = stat.S_ISDIR if directory else stat.S_ISREG
    return kind(info.st_mode) and not (getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT)


def digest(path):
    if ordinary(path):
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest()
    return None


def verify(build, uninstaller, manifest):
    expected = PUBLISHED.get(build)
    if expected is None or not ordinary(manifest.parent, directory=True):
        return False
    if (digest(uninstaller), digest(manifest)) != expected:
        return False
    if build == "124.69":
        return True  # This earlier branded migration installs into a different path.

    # The current release occupies the destination we need. Refuse a modified
    # or occupied tree *before* handing off to its verified uninstaller.
    with manifest.open(encoding="utf-8", newline="") as stream:
        files = {row["Path"]: row["SHA-256"] for row in csv.DictReader(stream)}
    files["Uninstall.exe"] = expected[0]
    files[manifest.name] = expected[1]
    folders = {parent.as_posix() for name in files for parent in Path(name).parents}
    root = manifest.parent
    def visit(folder):
        for item in folder.iterdir():
            name = item.relative_to(root).as_posix()
            if name in folders:
                if not ordinary(item, directory=True) or not visit(item):
                    return False
            elif name not in files or digest(item) != files.pop(name):
                return False
        return True
    return visit(root) and not files


if __name__ == "__main__":
    try:
        valid = len(sys.argv) == 4 and verify(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]))
    except (OSError, csv.Error, UnicodeError, KeyError):
        valid = False
    raise SystemExit(0 if valid else 1)
