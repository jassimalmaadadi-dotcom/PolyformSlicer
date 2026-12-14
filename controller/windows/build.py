"""Cross-build and assemble a portable, offline-installable Windows x64 ZIP.

Build dependencies are explicit local paths from the README. This command
copies runtime files and wheels. It never executes target Windows binaries.
"""
import argparse
import csv
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import sys
import zipfile

WINDOWS = Path(__file__).resolve().parent
NATIVE = WINDOWS.parents[1]
if __package__ in (None, ""):
    sys.path.insert(0, str(NATIVE))

from controller.release_version import release_version

NAME = "Polyform Slicer Companion"
WINDOWS_BUILD = "124.76"
WINDOWS_REVISION = WINDOWS_BUILD.replace(".", "")
WINDOWS_TAG = f"v1.1.4-companion.{WINDOWS_REVISION}"
OPENSSL_VERSION = "3.5.9"
WIN_RUNTIME_IGNORES = shutil.ignore_patterns("*.pdb", "*.pyc", "__pycache__", "pip", "pip-*.dist-info",
                                             "Scripts", "test", "tests", "idlelib", "ensurepip")


def sha256_file(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def locked_wheels(directory):
    records = (WINDOWS / "requirements-wheels.sha256").read_text().splitlines()
    expected = {name: digest for digest, name in (row.split() for row in records)}
    wheels = sorted(directory.glob("*.whl"))
    requirements = (WINDOWS / "requirements.txt").read_text().splitlines()
    versions = sorted("==".join(path.name.split("-")[:2]) for path in wheels)
    if versions != sorted(requirements) or set(expected) != {path.name for path in wheels}:
        raise ValueError("wheel_names_do_not_match_requirements")
    if any(sha256_file(path) != expected[path.name] for path in wheels):
        raise ValueError("wheel_hash_mismatch")
    return wheels


def copy_release_notices(folder, wheels):
    source = wheels / "zeroconf-0.154.0.tar.gz"
    if sha256_file(source) != "830315497af9bbd75924c2218cd3b64f0bde0e808ee316aabb5d9288836c0c43":
        raise ValueError("zeroconf_source_hash_mismatch")
    notices = folder / "notices"
    shutil.copytree(WINDOWS / "notices", notices)
    shutil.copyfile(source, notices / source.name)
    for name in ("CORRESPONDING-SOURCE.md", "RUNTIME-NOTICES.md"):
        shutil.copyfile(WINDOWS / name, folder / name)
    shutil.copyfile(NATIVE / "LICENSE", folder / "LICENSE")
    project = NATIVE / "THIRD_PARTY_NOTICES.md"
    shutil.copyfile(project, notices / "PROJECT-THIRD-PARTY-NOTICES.md")
    tag = "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer"
    source_url = f"{tag}/releases/download/{WINDOWS_TAG}/Polyform-Slicer-Companion-Windows-{WINDOWS_BUILD}-source.tar.gz"
    if source_url not in (folder / "CORRESPONDING-SOURCE.md").read_text(encoding="utf-8"):
        raise ValueError("windows_corresponding_source_version_mismatch")

    def project_link(match):
        path = match.group(1)
        if path == "LICENSE" or path.startswith(("https://", "http://", "#")):
            return match.group(0)
        target = NATIVE / path
        if not target.exists():
            raise ValueError("unresolved_project_notice_link")
        kind = "tree" if target.is_dir() else "blob"
        return f"]({tag}/{kind}/{WINDOWS_TAG}/{path})"

    index = re.sub(r"\]\(([^)]+)\)", project_link, project.read_text(encoding="utf-8"))
    (folder / "THIRD_PARTY_NOTICES.md").write_text(index, encoding="utf-8")


def windows_release_version():
    version, display = release_version()
    return f"{version}.{WINDOWS_REVISION}", f"{display} ({WINDOWS_BUILD})"


def launcher_resources(version, display):
    number = version.replace(".", ",")
    return f'''1 ICON "companion.ico"
1 VERSIONINFO
FILEVERSION {number}
PRODUCTVERSION {number}
FILEOS 0x40004L
FILETYPE 0x1L
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904b0"
        BEGIN
            VALUE "CompanyName", "Polyform"
            VALUE "FileDescription", "{NAME}"
            VALUE "FileVersion", "{display}"
            VALUE "ProductName", "{NAME}"
            VALUE "ProductVersion", "{display}"
            VALUE "OriginalFilename", "{NAME}.exe"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
'''


def install_wheel(package, destination):
    with zipfile.ZipFile(package) as wheel:
        for member in wheel.infolist():
            path = Path(member.filename)
            if member.is_dir() or path.is_absolute() or ".." in path.parts:
                continue
            if path.parts[0].endswith(".data"):
                if len(path.parts) < 3 or path.parts[1] not in ("purelib", "platlib"):
                    continue
                path = Path(*path.parts[2:])
            target = destination / path
            if target.exists():
                raise ValueError("colliding_wheel_entry")
            target.parent.mkdir(parents=True, exist_ok=True)
            with wheel.open(member) as source, target.open("xb") as sink:
                shutil.copyfileobj(source, sink)


def copy_source(root):
    for relative in ("controller", "controller/server", "controller/windows"):
        source = NATIVE / relative
        destination = root / relative
        destination.mkdir(parents=True, exist_ok=True)
        for path in sorted(source.glob("*.py")):
            if path.name not in {"build.py", "build_installer.py", "build_update.py", "release_version.py"}:
                shutil.copy2(path, destination / path.name)
    shutil.copy2(WINDOWS / "launch.pyw", root)
    shutil.copy2(NATIVE / "controller/printer-link/Resources/printer.cer", root / "controller/windows")


def build(args):
    required = [
        args.python / "pythonw.exe", args.python / "python.exe", args.python / "DLLs/_tkinter.pyd", args.python / "tcl/tk8.6",
        args.openssl / "libcrypto.a", args.openssl / "LICENSE.txt", args.openssl / "include/openssl/opensslv.h", args.toolchain / "x86_64-w64-mingw32-clang",
        args.toolchain / "llvm-rc", args.icon,
    ]
    if not all(path.exists() for path in required):
        raise FileNotFoundError("one or more build dependencies are missing")
    version_header = (args.openssl / "include/openssl/opensslv.h").read_text()
    if not re.search(r'^#\s*define\s+OPENSSL_VERSION_STR\s+"' + re.escape(OPENSSL_VERSION) + r'"$', version_header, re.MULTILINE):
        raise ValueError("openssl_version_does_not_match_build_pin")
    wheels = locked_wheels(args.wheels)
    version, display = windows_release_version()
    if len(args.relay_host) > 253 or not re.fullmatch(r"[a-z0-9-]+(?:\.[a-z0-9-]+)+", args.relay_host) or not re.search(r"[a-z]", args.relay_host.rsplit(".", 1)[1]):
        raise ValueError("relay_host_must_be_a_dns_hostname")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    if args.output.exists():
        raise FileExistsError("the output already exists")
    with tempfile.TemporaryDirectory(prefix="polyform-windows-", dir=args.output.parent) as temp:
        scratch = Path(temp)
        folder = scratch / NAME
        folder.mkdir()
        copy_source(folder)
        copy_release_notices(folder, args.wheels)
        (folder / "controller/windows/relay-host.txt").write_text(args.relay_host + "\n", encoding="ascii")
        shutil.copytree(args.python, folder / "runtime", ignore=WIN_RUNTIME_IGNORES)
        shutil.copy2(args.openssl / "LICENSE.txt", folder / "OpenSSL-LICENSE.txt")
        python_site = folder / "runtime/Lib/site-packages"
        python_site.mkdir(exist_ok=True)
        for wheel in wheels:
            install_wheel(wheel, python_site)

        icon_payload = args.icon.read_bytes()
        if icon_payload[:8] != b"\x89PNG\r\n\x1a\n" or struct.unpack(">II", icon_payload[16:24]) != (256, 256):
            raise ValueError("the icon must be a 256 by 256 PNG")
        icon = folder / "controller/windows/companion.ico"
        icon.write_bytes(struct.pack("<HHHBBBBHHII", 0, 1, 1, 0, 0, 0, 0, 1, 32, len(icon_payload), 22) + icon_payload)
        (scratch / "companion.rc").write_text(launcher_resources(version, display), encoding="ascii")
        shutil.copy2(icon, scratch / "companion.ico")
        subprocess.run([args.toolchain / "llvm-rc", "/fo", "companion.res", "companion.rc"], check=True, cwd=scratch)
        compiler = args.toolchain / "x86_64-w64-mingw32-clang"
        # Keep source locations in diagnostics relative to the repository.
        source_map = f"-ffile-prefix-map={NATIVE}=."
        subprocess.run([compiler, source_map, "-Wall", "-Wextra", "-Werror", "-O2", "-mwindows", "-municode", "-s", "-Wl,--no-insert-timestamp",
                        WINDOWS / "launcher.c", scratch / "companion.res", "-o", folder / (NAME + ".exe")], check=True)
        pake = NATIVE / "Packages/PrinterFileTransfer/Sources/CPakePairing"
        subprocess.run([
            compiler, source_map, "-Wall", "-Wextra", "-O2", "-s", "-shared", "-Wl,--no-insert-timestamp", "-I", pake / "include", "-I", args.openssl / "include",
            pake / "StudioPakePairing.c", WINDOWS / "pake.def", args.openssl / "libcrypto.a",
            "-lws2_32", "-lcrypt32", "-lbcrypt", "-ladvapi32", "-luser32",
            "-o", folder / "controller/windows/studio-pake.dll"
        ], check=True)

        shutil.copy2(WINDOWS / "README.md", folder / "README.md")
        checksums = {}
        for path in sorted(p for p in folder.rglob("*") if p.is_file()):
            checksums[path.relative_to(folder).as_posix()] = sha256_file(path)
        build_id = hashlib.sha256(json.dumps(checksums, sort_keys=True).encode()).hexdigest()
        release = {"build_id": build_id, "version": display, "client_min": 1, "client_max": 2,
                   "remote_protocol": 3, "data_read_min": 1, "data_read_max": 1, "data_write": 1}
        identity = folder / "controller/companion-build.json"
        identity.write_text(json.dumps(release, sort_keys=True) + "\n")
        checksums[identity.relative_to(folder).as_posix()] = sha256_file(identity)
        with (folder / "package-checksums.csv").open("w", newline="") as manifest:
            writer = csv.writer(manifest)
            writer.writerow(("Path", "SHA-256"))
            writer.writerows(checksums.items())
        temporary = scratch / "package.zip"
        with zipfile.ZipFile(temporary, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for path in sorted(p for p in folder.rglob("*") if p.is_file()):
                # Stable ZIP metadata regardless of source mtimes, umask or scratch path.
                entry = zipfile.ZipInfo(path.relative_to(scratch).as_posix(), (2024, 1, 1, 0, 0, 0))
                entry.compress_type = zipfile.ZIP_DEFLATED
                entry.external_attr = (0o100644 | (0o111 if path.suffix == ".exe" else 0)) << 16
                with path.open("rb") as source, archive.open(entry, "w") as output:
                    shutil.copyfileobj(source, output)
        os.link(temporary, args.output)
    print(args.output)
    print("SHA-256 " + sha256_file(args.output))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("python", "wheels", "openssl", "toolchain", "icon", "output"):
        parser.add_argument("--" + option, type=lambda p: Path(p).resolve(), required=True)
    parser.add_argument("--relay-host", required=True)
    build(parser.parse_args())
