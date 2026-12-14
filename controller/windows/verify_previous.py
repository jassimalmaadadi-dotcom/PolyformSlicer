"""Authenticate the previous installed Windows payload before running its uninstaller."""
import csv
import hashlib
import os
from pathlib import Path
import stat
import sys


# Matched pairs from the published Setup executables and their portable ZIPs.
PUBLISHED = {
    # Private 1.1.4 beta. The pinned pair is from the matching local Setup and ZIP.
    "124.75": ("82bea1cd3ca68d28dc5a8722227fe21a159bca2f1fa2b693f6db461f13a17942",
               "ccfae04bc6d9ea4d8f0b74c9c08140dd3b15ed808862e22ecfcb64bc05e3ba93"),
    "124.74": ("905ded052f59b2bf27216980926fd454bfafc9a320e855f7940f40732a70704f",
               "8854bb5a77e7213ca48b28288be45d6491e5fd2a6e207355a928fdba11d020d5"),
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

    return verify_tree(manifest, expected)


def verify_tree(manifest, expected, *, partial=False):
    # The current release occupies the destination we need. Refuse a modified
    # or occupied tree *before* handing off to its verified uninstaller.
    with manifest.open(encoding="utf-8", newline="") as stream:
        rows = list(csv.DictReader(stream))
        files = {row["Path"]: row["SHA-256"] for row in rows}
    if len(rows) != len(files) or "Uninstall.exe" in files or manifest.name in files:
        return False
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
            elif name not in files or item.lstat().st_nlink != 1 or digest(item) != files.pop(name):
                return False
        return True
    return visit(root) and (partial or not files)


def discard_tree(path, hashes):
    """Resume interrupted cleanup, keeping the trusted file list until the very end."""
    if path.resolve(strict=True) != path or not ordinary(path, directory=True):
        raise ValueError("unsafe cleanup path")
    manifest = path / "package-checksums.csv"
    if os.path.lexists(manifest):
        if digest(manifest) != hashes[1] or not verify_tree(manifest, hashes, partial=True):
            raise ValueError("unrecognized backup")
        for base, folders, files in os.walk(path, topdown=False):
            for name in files:
                item = Path(base) / name
                if item != manifest:
                    item.unlink()
            for name in folders:
                (Path(base) / name).rmdir()
        manifest.unlink()
    path.rmdir()


def setup_backup(app, build):
    if build == "124.69" or build not in PUBLISHED:
        raise ValueError("unsupported upgrade")
    return app.with_name(f".PolyformSlicerCompanion-rollback-{build}.tmp")


def collect_previous(app, build):
    # A separate versioned backup cannot obstruct a later upgrade. Remove
    # exactly its authenticated remainder, never another version's files.
    folder = setup_backup(app, build)
    if os.path.lexists(folder):
        discard_tree(folder, PUBLISHED[build])


def resume_setup(build, app, stage):
    """Resume a registered same-name Setup after either rename, without guessing."""
    manifest = "package-checksums.csv"
    if build == "124.69" or build not in PUBLISHED or app.parent.resolve(strict=True) != app.parent:
        return 1
    backup = setup_backup(app, build)
    if not os.path.lexists(backup):
        return 0 if verify(build, app / "Uninstall.exe", app / manifest) else 1
    if not verify(build, backup / "Uninstall.exe", backup / manifest):
        return 1
    if not os.path.lexists(app):
        backup.rename(app)
        return 0
    if not ordinary(app, directory=True):
        return 1
    # The second rename finished. Only an exact copy of this Setup can
    # complete registration. No mutable files or alternate installer qualify.
    hashes = [digest(stage / name) for name in ("Uninstall.exe", manifest)]
    return 2 if all(hashes) and verify_tree(app / manifest, hashes) else 1


if __name__ == "__main__":
    try:
        if len(sys.argv) == 4 and sys.argv[1] == "--resume":
            raise SystemExit(resume_setup(sys.argv[2], Path(sys.argv[3]), Path(__file__).resolve().parents[2]))
        if len(sys.argv) == 4 and sys.argv[1] == "--discard":
            collect_previous(Path(sys.argv[3]), sys.argv[2])
            valid = True
        else:
            valid = len(sys.argv) == 4 and verify(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]))
    except (OSError, csv.Error, ValueError, KeyError):
        valid = False
    raise SystemExit(0 if valid else 1)
