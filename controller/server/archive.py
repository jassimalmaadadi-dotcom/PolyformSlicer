"""Bounded validation of the application's sliced 3MF container, never extraction."""
import hashlib
import re
import stat
import struct
import time
import zipfile

MAX_ARTIFACT = 1 << 30
MAX_MEMBERS = 4096
MAX_DIRECTORY = 8 << 20
MAX_MEMBER_BYTES = 512 << 20
MAX_EXPANDED_BYTES = 2 << 30
CHUNK = 64 << 10


class ArchiveRejected(Exception):
    pass


def validate_archive(path, *, clock=time.monotonic):
    deadline = clock() + 60
    # Reject huge central directories BEFORE ZipFile allocates entries. ZIP64,
    # multipart and appended data are unnecessary for this bounded app profile.
    with open(path, "rb") as source:
        if source.read(4) != b"PK\x03\x04":
            raise ArchiveRejected()
        source.seek(0, 2)
        size = source.tell()
        if size <= 0 or size > MAX_ARTIFACT:
            raise ArchiveRejected()
        source.seek(max(0, size - 65_557))
        tail = source.read(65_557)
    at = tail.rfind(b"PK\x05\x06")
    if at < 0 or len(tail) - at < 22:
        raise ArchiveRejected()
    _, disk, directory_disk, on_disk, count, directory_size, offset, comment = struct.unpack_from("<4s4H2IH", tail, at)
    eocd = size - len(tail) + at
    if (disk or directory_disk or on_disk != count or not 1 <= count <= MAX_MEMBERS or
            directory_size > MAX_DIRECTORY or offset + directory_size != eocd or
            at + 22 + comment != len(tail)):
        raise ArchiveRejected()
    seen = set()
    plates = []
    plate_digests = {}
    sidecar_digests = {}
    expanded = 0
    try:
        with zipfile.ZipFile(path) as archive:
            entries = archive.infolist()
            if len(entries) != count:
                raise ArchiveRejected()
            for entry in entries:
                name = entry.filename
                pieces = name.rstrip("/").split("/")
                if (len(name.encode("utf-8")) > 512 or not name.isascii() or
                        any(ord(c) < 32 or c in "\\:" for c in name) or
                        any(p in ("", ".", "..") for p in pieces) or
                        name.casefold() in seen):
                    raise ArchiveRejected()
                seen.add(name.casefold())
                if not (name == "[Content_Types].xml" or name.startswith(("Metadata/", "3D/", "_rels/"))):
                    raise ArchiveRejected()
                sidecar = re.fullmatch(r"Metadata/plate_([1-9]|[1-5][0-9]|6[0-4])\.gcode\.md5", name)
                if sidecar and entry.file_size != 32:
                    raise ArchiveRejected()
                if not sidecar and not name.endswith("/") and name.rsplit(".", 1)[-1].lower() not in ("xml", "rels", "model", "config", "json", "gcode", "png", "jpg", "jpeg"):
                    raise ArchiveRejected()
                mode = entry.external_attr >> 16
                if stat.S_IFMT(mode) not in (0, stat.S_IFREG, stat.S_IFDIR):
                    raise ArchiveRejected()
                if entry.flag_bits & 1 or entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
                    raise ArchiveRejected()
                if entry.file_size > MAX_MEMBER_BYTES or entry.file_size > max(entry.compress_size, 1) * 200:
                    raise ArchiveRejected()
                expanded += entry.file_size
                if expanded > MAX_EXPANDED_BYTES:
                    raise ArchiveRejected()
                plate = re.fullmatch(r"Metadata/plate_([1-9]|[1-5][0-9]|6[0-4])\.gcode", name)
                if plate and entry.file_size:
                    plates.append(int(plate[1]))
                # MD5 is a Bambu compatibility checksum, not authentication.
                # Whole-archive SHA-256 remains required by the upload API.
                digest = hashlib.md5(usedforsecurity=False) if plate else None
                sidecar_bytes = bytearray() if sidecar else None
                actual = 0
                with archive.open(entry) as member:
                    while True:
                        if clock() > deadline:
                            raise ArchiveRejected()
                        chunk = member.read(CHUNK)
                        if not chunk:
                            break
                        actual += len(chunk)
                        if actual > entry.file_size:
                            raise ArchiveRejected()
                        if digest is not None:
                            digest.update(chunk)
                        if sidecar_bytes is not None:
                            sidecar_bytes.extend(chunk)  # entry is exactly 32 bytes
                if actual != entry.file_size:
                    raise ArchiveRejected()
                if plate and actual:
                    plate_digests[int(plate[1])] = digest.hexdigest()
                if sidecar:
                    if re.fullmatch(rb"[0-9a-fA-F]{32}", sidecar_bytes) is None:
                        raise ArchiveRejected()
                    sidecar_digests[int(sidecar[1])] = sidecar_bytes.decode("ascii").lower()
    except (zipfile.BadZipFile, RuntimeError, ValueError, OSError, NotImplementedError):
        raise ArchiveRejected() from None
    if "[content_types].xml" not in seen or not plates:
        raise ArchiveRejected()
    if any(plate_digests.get(plate) != digest for plate, digest in sidecar_digests.items()):
        raise ArchiveRejected()
    return sorted(plates)
