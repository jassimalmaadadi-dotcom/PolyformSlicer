"""One strict payload reader for Setup, offline release assembly and signed updates."""
import csv
import hashlib
import json
import os
from pathlib import PurePosixPath
import re
import stat
import zipfile

from controller.companion_identity import identity
from .verify_previous import digest, ordinary, verify_tree

PRODUCT = "Polyform Slicer Companion"
MANIFEST = "package-checksums.csv"
UNINSTALL = "Uninstall.exe"
BUILD = "controller/companion-build.json"
ALLOWED_PART = re.compile(r"[A-Za-z0-9_+(). \-]+")
RESERVED_NAME = re.compile(r"CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]", re.IGNORECASE)


def number(version):
    match = re.fullmatch(r"v\d+\.\d+(?:\.\d+)? Beta \(((?:[1-9]\d{0,3})\.(?:0|[1-9]\d{0,3}))\)", version)
    if not match:
        raise ValueError("invalid Windows release")
    return match[1]


def read_payload(archive, destination, *, signed_update=False):
    """Caller authenticates the complete update ZIP (including the NSIS uninstaller) first."""
    with zipfile.ZipFile(archive) as release:
        records = release.infolist()
        if len(records) > 20000 or sum(item.file_size for item in records) > 512 << 20:
            raise ValueError("oversize package")
        paths = {}
        folded = set()
        for record in records:
            path = PurePosixPath(record.filename)
            if (record.is_dir() or not path.parts or path.parts[0] != PRODUCT or len(path.parts) < 2
                    or path.as_posix() != record.orig_filename
                    or stat.S_IFMT(record.external_attr >> 16) not in (0, stat.S_IFREG)):
                raise ValueError("unexpected package path")
            relative = PurePosixPath(*path.parts[1:])
            if any(not ALLOWED_PART.fullmatch(part) or part.endswith((" ", ".")) or
                   RESERVED_NAME.fullmatch(part.partition(".")[0].rstrip(" ")) for part in relative.parts):
                raise ValueError("unsafe package path")
            if relative.as_posix().casefold() in folded:
                raise ValueError("duplicate Windows path")
            folded.add(relative.as_posix().casefold())
            paths[relative.as_posix()] = record
        if (MANIFEST not in paths or paths[MANIFEST].file_size > 4 << 20
                or (UNINSTALL in paths) != signed_update):
            raise ValueError("wrong package type")
        raw_manifest = release.read(paths[MANIFEST])
        rows = list(csv.DictReader(raw_manifest.decode("utf-8").splitlines()))
        expected = {row["Path"]: row["SHA-256"] for row in rows}
        if len(expected) != len(rows) or set(expected) != set(paths) - {MANIFEST, UNINSTALL}:
            raise ValueError("incomplete package manifest")
        for path, record in paths.items():
            local = destination / path
            local.parent.mkdir(parents=True, exist_ok=True)
            checksum = hashlib.sha256()
            with release.open(record) as source, local.open("xb") as output:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    checksum.update(chunk)
                    output.write(chunk)
            if path in expected and checksum.hexdigest() != expected[path]:
                raise ValueError("package hash mismatch")
    return sorted(paths)


def payload_receipt(folder, *, expected=None):
    """Bind the entire tree and release label, not just the marketing version."""
    if folder.resolve(strict=True) != folder or not ordinary(folder, directory=True):
        raise ValueError("unsafe installation")
    hashes = [digest(folder / UNINSTALL), digest(folder / MANIFEST)]
    if any(value is None for value in hashes) or not verify_tree(folder / MANIFEST, hashes):
        raise ValueError("installation changed")
    release = identity(folder / BUILD)
    with (folder / MANIFEST).open(encoding="utf-8", newline="") as stream:
        files = {row["Path"]: row["SHA-256"] for row in csv.DictReader(stream)}
    required = {PRODUCT + ".exe", "runtime/pythonw.exe", "runtime/python.exe", "launch.pyw", BUILD}
    if not required.issubset(files) or (folder / UNINSTALL).stat().st_size == 0:
        raise ValueError("incomplete Companion")
    del files[BUILD]
    if release["build_id"] != hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest():
        raise ValueError("release identity mismatch")
    number(release["version"])
    result = {"release": release, "hashes": hashes}
    if expected is not None and result != expected:
        raise ValueError("release receipt mismatch")
    return result


def signed_receipt(record, destination=None):
    """Derive the expected receipt from the signed bytes before touching the staging tree."""
    if not ordinary(record.archive) or record.archive.stat().st_nlink != 1:
        raise ValueError("unsafe update archive")
    if os.name == "nt":
        # Lock the archive against mutation or replacement for its entire read.
        from .artifacts import open_private_file
        source = os.fdopen(open_private_file(record.archive), "rb")
    else:
        source = record.archive.open("rb")
    with source as archive:
        if hashlib.file_digest(archive, "sha256").hexdigest() != record.sha256:
            raise ValueError("archive changed")
        archive.seek(0)
        with zipfile.ZipFile(archive) as package:
            def member(name, limit):
                entry = package.getinfo(PRODUCT + "/" + name)
                if not 0 < entry.file_size <= limit:
                    raise ValueError("invalid package receipt")
                return package.read(entry)
            try:
                receipt = {"hashes": [hashlib.sha256(member(name, 4 << 20)).hexdigest()
                                      for name in (UNINSTALL, MANIFEST)],
                           "release": json.loads(member(BUILD, 4096))}
            except KeyError:
                raise ValueError("incomplete update") from None
        if destination is not None:
            archive.seek(0)
            read_payload(archive, destination, signed_update=True)
            payload_receipt(destination, expected=receipt)
        archive.seek(0)
        if hashlib.file_digest(archive, "sha256").hexdigest() != record.sha256:
            raise ValueError("archive changed")
        return receipt


def extract_update(record, destination, old):
    if tuple(map(int, record.build.split("."))) <= tuple(map(int, number(old["version"]).split("."))):
        raise ValueError("not an upgrade")
    receipt = signed_receipt(record, destination)
    new = receipt["release"]
    if (number(new["version"]) != record.build or new["build_id"] == old["build_id"]
            or new["remote_protocol"] != old["remote_protocol"]
            or new["client_min"] > old["client_min"] or new["client_max"] < old["client_max"]
            or not new["data_read_min"] <= old["data_write"] <= new["data_read_max"]
            or not old["data_read_min"] <= new["data_write"] <= old["data_read_max"]):
        raise ValueError("incompatible update")
    return receipt
