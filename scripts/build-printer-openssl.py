#!/usr/bin/env python3
"""Build the pinned OpenSSL source-only SwiftPM binary target on Apple silicon."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import platform
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

from native_inputs import BUILD, OPENSSL_ARCHIVE_SHA256, OPENSSL_VERSION, REPO, sha256

ARCHIVE = f"openssl-{OPENSSL_VERSION}.tar.gz"
URL = f"https://github.com/openssl/openssl/releases/download/openssl-{OPENSSL_VERSION}/{ARCHIVE}"
PACKAGE = REPO / "Packages/PrinterFileTransfer"
OUTPUT = PACKAGE / "Binary/PrinterOpenSSL.xcframework"
PLATFORMS = {
    "device": ("iphoneos", "ios64-xcrun", "-target arm64-apple-ios26.0", "26.0"),
    "simulator": ("iphonesimulator", "iossimulator-arm64-xcrun", "-target arm64-apple-ios26.0-simulator", "26.0"),
    "macos": ("macosx", "darwin64-arm64", "-mmacosx-version-min=14.0", "14.0"),
}
# This library is embedded and carries no configuration, providers or CA store.
# Keep compiled defaults independent of the checkout and use DESTDIR for output.
INSTALL_PREFIX = PurePosixPath("/polyform/openssl")
OPTIONS = ["no-shared", "no-dso", "no-engine", "no-legacy", "no-autoload-config", "no-tests"]


def fetch(destination):
    request = urllib.request.Request(URL, headers={"User-Agent": "Studio-Source-Build/0.1"})
    with urllib.request.urlopen(request, timeout=60) as response, destination.open("xb") as stream:
        remaining = 64 << 20
        while chunk := response.read(1 << 20):
            remaining -= len(chunk)
            if remaining < 0:
                raise ValueError("OpenSSL download exceeded the source size limit")
            stream.write(chunk)


def unpack(archive_path, destination):
    if sha256(archive_path) != OPENSSL_ARCHIVE_SHA256:
        raise ValueError("OpenSSL archive hash differs from the source pin")
    source_name = f"openssl-{OPENSSL_VERSION}"
    with tarfile.open(archive_path, "r:gz") as archive:
        files = archive.getmembers()
        if len(files) > 100_000 or sum(item.size for item in files) > 1 << 30:
            raise ValueError("OpenSSL archive exceeded the extraction budget")
        for item in files:
            path = PurePosixPath(item.name)
            if (not path.parts or path.parts[0] != source_name or ".." in path.parts
                    or not (item.isfile() or item.isdir())):
                raise ValueError("Unexpected or unsafe OpenSSL source archive member")
        for item in files:
            output = destination.joinpath(*PurePosixPath(item.name).parts)
            if item.isdir():
                output.mkdir(parents=True, exist_ok=True)
            else:
                output.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(item) as source, output.open("xb") as target:
                    shutil.copyfileobj(source, target)
                output.chmod(0o600 | (item.mode & 0o100))
    return destination / source_name


def build_slice(source, root, name, jobs):
    sdk_name, target, cflags, deployment = PLATFORMS[name]
    build, install, stage = (root / f"{kind}-{name}" for kind in ("build", "install", "stage"))
    prefix = install.joinpath(*INSTALL_PREFIX.parts[1:])
    build.mkdir()
    stage.mkdir()
    environment = os.environ.copy()
    for key in ("MAKEFLAGS", "MFLAGS", "CC", "CXX", "CFLAGS", "CPPFLAGS", "LDFLAGS", "ARCHFLAGS",
                "OPENSSL_CONF", "OPENSSL_MODULES"):
        environment.pop(key, None)
    environment.update(CFLAGS=cflags, ZERO_AR_DATE="1", SDKROOT=subprocess.check_output(
        ["xcrun", "--sdk", sdk_name, "--show-sdk-path"], text=True).strip())
    inputs = [prefix / f"lib/lib{kind}.a" for kind in ("ssl", "crypto")]
    library = stage / "libPrinterOpenSSL.a"
    # Configure records the source directory in Make variable values. A
    # relative path keeps a checkout path with spaces out of those values.
    configure = os.path.relpath(source / "Configure", build)
    commands = [
        ["/usr/bin/perl", configure, target, f"--prefix={INSTALL_PREFIX}",
         f"--openssldir={INSTALL_PREFIX / 'ssl'}", "--libdir=lib", *OPTIONS],
        ["/usr/bin/make", f"-j{jobs}", "build_libs"],
        ["/usr/bin/make", f"-j{jobs}", f"DESTDIR={install}", "install_dev"],
        ["xcrun", "libtool", "-static", "-o", library, *inputs],
    ]
    for index, args in enumerate(commands):
        with (root / f"{name}-{index}.log").open("w") as log:
            subprocess.run(args, check=True, cwd=build, env=environment, stdout=log,
                           stderr=subprocess.STDOUT, timeout=900)
    headers = stage / "Headers"
    shutil.copytree(prefix / "include", headers)
    (headers / "PrinterOpenSSL.h").write_text(
        "#pragma once\n#include <openssl/ssl.h>\n#include <openssl/crypto.h>\n#include <openssl/evp.h>\n#include <openssl/x509v3.h>\n")
    (headers / "module.modulemap").write_text('module PrinterOpenSSL [system] {\n  header "PrinterOpenSSL.h"\n  export *\n}\n')
    def names(path):
        return subprocess.check_output(["xcrun", "ar", "-t", path], text=True).splitlines()
    members = sorted(name for path in inputs for name in names(path) if not name.startswith("__.SYMDEF"))
    if members != sorted(name for name in names(library) if not name.startswith("__.SYMDEF")):
        raise ValueError("Combined OpenSSL archive changed archive member membership")
    return ["-library", library, "-headers", headers], {
        "platform": name, "architecture": "arm64", "minimum_os": deployment,
        "input_libraries": {path.name: {"bytes": path.stat().st_size, "sha256": sha256(path)} for path in inputs},
        "combined_library_sha256": sha256(library), "preserved_object_members": len(members)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="Reuse a locally cached copy of the pinned source archive")
    parser.add_argument("--jobs", choices=(1, 2), default=2, type=int)
    args = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        parser.error("The static transport framework requires Apple silicon and Xcode.")
    if OUTPUT.exists():
        parser.error("The transport framework already exists. Rebuild in a source-only checkout.")
    BUILD.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="openssl-", dir=BUILD))
    archive = args.archive.resolve() if args.archive else root / ARCHIVE
    print(f"OpenSSL build logs: {root}", flush=True)
    if not args.archive:
        fetch(archive)
    source = unpack(archive, root)
    license_file = source / "LICENSE.txt"
    if sha256(license_file) != sha256(PACKAGE / "Licenses/OpenSSL-LICENSE.txt"):
        raise ValueError("OpenSSL license differs from the checked-in notice")
    inputs, slices = [], []
    for name in PLATFORMS:
        operands, record = build_slice(source, root, name, args.jobs)
        inputs += operands
        slices.append(record)
    framework = root / OUTPUT.name
    subprocess.run(["xcodebuild", "-create-xcframework", *inputs, "-output", framework], check=True, timeout=60)
    shutil.copyfile(license_file, framework / "LICENSE.txt")
    manifest = {
        "version": f"OpenSSL {OPENSSL_VERSION}", "module": "PrinterOpenSSL", "input_prefixes_modified": False,
        "compiled_install_prefix": str(INSTALL_PREFIX), "compiled_config_directory": str(INSTALL_PREFIX / "ssl"),
        "source_archive_sha256": OPENSSL_ARCHIVE_SHA256, "builder_sha256": sha256(Path(__file__)), "slices": slices,
        "xcframework_files": {p.relative_to(framework).as_posix(): sha256(p)
                              for p in sorted(framework.rglob("*")) if p.is_file()},
        "license_sha256": sha256(license_file),
    }
    (framework / "SourceBuildManifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    framework.rename(OUTPUT)
    print("Built PrinterOpenSSL for arm64 iOS device, iOS simulator and macOS")


if __name__ == "__main__":
    main()
