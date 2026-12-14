"""Build a local NSIS installer from the verified Windows ZIP."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tempfile
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from controller.companion_identity import identity
from controller.windows.update_package import read_payload
from controller.windows.build import sha256_file, windows_release_version

HERE = Path(__file__).resolve().parent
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
