"""Build a local NSIS installer from the verified Windows ZIP."""
import argparse
import csv
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tempfile
import sys
import zipfile

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from controller.companion_identity import identity
from controller.windows.build import sha256_file, windows_release_version

HERE = Path(__file__).resolve().parent
PRODUCT = "Polyform Slicer Companion"
MANIFEST = "package-checksums.csv"
ALLOWED_PART = re.compile(r"[A-Za-z0-9_+(). \-]+")
RESERVED_NAME = re.compile(r"CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]", re.IGNORECASE)


def read_payload(archive, destination):
    """Only copy the manifest-verified product, including the original manifest."""
    with zipfile.ZipFile(archive) as release:
        records = release.infolist()
        paths = {}
        folded = set()
        for record in records:
            path = PurePosixPath(record.filename)
            if record.is_dir() or not path.parts or path.parts[0] != PRODUCT or len(path.parts) < 2:
                raise ValueError("unexpected package path")
            relative = PurePosixPath(*path.parts[1:])
            if any(not ALLOWED_PART.fullmatch(part) or part.endswith((" ", ".")) or
                   RESERVED_NAME.fullmatch(part.partition(".")[0]) for part in relative.parts):
                raise ValueError("unsafe package path")
            if relative.as_posix().casefold() in folded:
                raise ValueError("duplicate Windows path")
            folded.add(relative.as_posix().casefold())
            paths[relative.as_posix()] = record
        raw_manifest = release.read(paths[MANIFEST])
        rows = list(csv.DictReader(raw_manifest.decode("utf-8").splitlines()))
        expected = {row["Path"]: row["SHA-256"] for row in rows}
        if len(expected) != len(rows) or set(expected) != set(paths) - {MANIFEST}:
            raise ValueError("incomplete package manifest")
        for path, record in paths.items():
            local = destination / path
            local.parent.mkdir(parents=True, exist_ok=True)
            digest = hashlib.sha256()
            with release.open(record) as source, local.open("xb") as output:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    digest.update(chunk)
                    output.write(chunk)
            if path != MANIFEST and digest.hexdigest() != expected[path]:
                raise ValueError("package hash mismatch")
    return sorted(paths)


def generate_paths(paths, output):
    groups = {}
    directories = set()
    for path in map(PurePosixPath, paths):
        groups.setdefault(path.parent, []).append(path)
        directories.update(parent for parent in path.parents if parent != PurePosixPath("."))
    install = ["!macro InstallPayload"]
    for parent, files in groups.items():
        suffix = "" if parent == PurePosixPath(".") else "\\" + str(parent).replace("/", "\\")
        install.append(f'    SetOutPath "$StageDir{suffix}"')
        install.extend(f'    File "payload/{path.as_posix()}"' for path in files)
    remove = ["!macro RemovePayload ROOT"]
    remove_dirs = ["!macro RemovePayloadDirectories ROOT"]
    checks = ["!macro CheckPayloadDirs"]
    for path in paths:
        remove.append('    Delete "${ROOT}\\' + path.replace("/", "\\") + '"')
    for directory in sorted(directories, key=lambda path: (-len(path.parts), path.as_posix())):
        relative = str(directory).replace("/", "\\")
        remove_dirs.append('    RMDir "${ROOT}\\' + relative + '"')
        checks.extend(('    Push "$INSTDIR\\' + relative + '"', '    Call un.CheckDirectory'))
    output.write_text("\n".join((*install, "!macroend", *remove, "!macroend", *remove_dirs, "!macroend", *checks, "!macroend", "")))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ("zip", "makensis", "nsis-dir", "output"):
        parser.add_argument("--" + argument, type=lambda value: Path(value).resolve(), required=True)
    args = parser.parse_args()
    if args.output.exists():
        raise FileExistsError(args.output)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="companion-installer-", dir=args.output.parent) as work:
        folder = Path(work)
        payload = folder / "payload"
        paths = read_payload(args.zip, payload)
        version, display = windows_release_version()
        release_file = payload / "controller/companion-build.json"
        if not release_file.is_file() or identity(release_file)["version"] != display:
            raise ValueError("package version does not match this installer source")
        generate_paths(paths, folder / "payload.nsh")
        shutil.copyfile(HERE / "installer.nsi", folder / "installer.nsi")
        environment = dict(os.environ, NSISDIR=str(args.nsis_dir))
        subprocess.run([args.makensis, "-NOCD", "-V2", "-WX", f"-DPRODUCT_VERSION={version}",
                        f"-DCANDIDATE_BUILD={int(version.rsplit('.', 1)[1])}",
                        f"-DRELEASE_LABEL={display}", "installer.nsi"], cwd=folder, env=environment, check=True)
        os.link(folder / "Polyform-Slicer-Companion-Windows-x64-Setup.exe", args.output)
    print(json.dumps({"output": str(args.output), "payload_files": len(paths),
                      "zip_sha256": sha256_file(args.zip),
                      "installer_sha256": sha256_file(args.output)}))


if __name__ == "__main__":
    main()
