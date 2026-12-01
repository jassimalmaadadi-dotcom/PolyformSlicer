#!/usr/bin/env python3
"""Regression checks for the local source-candidate boundary."""
import hashlib
from pathlib import Path, PurePosixPath
import struct
import tempfile
import unittest
import zlib

import public_source as release


def chunk(kind: bytes, payload: bytes = b"") -> bytes:
    return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload))


class PublicSourceTests(unittest.TestCase):
    def setUp(self):
        temp_root = Path(tempfile.gettempdir()).resolve()
        if release.has_git_ancestry(temp_root):
            temp_root = Path("/tmp").resolve()
        if release.has_git_ancestry(temp_root):
            self.fail("A temporary directory outside Git is required")
        self.temporary = tempfile.TemporaryDirectory(dir=temp_root)
        self.addCleanup(self.temporary.cleanup)
        self.base = Path(self.temporary.name)
        self.source = self.base / "private"
        self.destination = self.base / "candidate"
        self.source.mkdir()
        self.write("Studio/Main.swift", b"let version = 1\n")
        self.manifest()

    def write(self, name: str, data: bytes):
        path = self.source / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def manifest(self, *extra: str):
        rows = [f"{release.MANIFEST}\t0644\ttext", "Studio/Main.swift\t0644\ttext", *extra]
        records = []
        for row in sorted(rows):
            path, mode, kind, *digest = row.split("\t")
            records.append("\t".join((mode, kind, path, *digest)))
        self.write(release.MANIFEST, ("\n".join(records) + "\n").encode())

    def test_export_uses_allowlist_and_is_reproducible(self):
        self.write(".git/config", b"private Git metadata")
        self.write("Studio/Unreviewed.swift", b"private input")
        first = release.export(self.source, self.destination)
        second = release.export(self.source, self.base / "candidate-two")
        self.assertEqual(first, second)
        self.assertEqual(first, release.verify(self.destination))
        self.assertFalse((self.destination / ".git").exists())
        self.assertFalse((self.destination / "Studio/Unreviewed.swift").exists())

    def test_detects_text_change_and_unlisted_directory(self):
        release.export(self.source, self.destination)
        file = self.destination / "Studio/Main.swift"
        original = file.read_bytes()
        file.write_bytes(b"let version = 2\n")
        with self.assertRaisesRegex(release.SourceError, "SOURCE_SNAPSHOT"):
            release.verify(self.destination)
        file.write_bytes(original)
        (self.destination / ".git").mkdir()
        with self.assertRaisesRegex(release.SourceError, "unexpected directory"):
            release.verify(self.destination)

    def test_refuses_to_overwrite_destination(self):
        self.destination.mkdir()
        existing = self.destination / "existing"
        existing.write_text("keep")
        with self.assertRaisesRegex(release.SourceError, "already exists"):
            release.export(self.source, self.destination)
        self.assertEqual("keep", existing.read_text())

    def test_refuses_output_beneath_a_checkout(self):
        parent = self.base / "existing-checkout"
        parent.mkdir()
        (parent / ".git").write_text("gitdir: elsewhere\n")
        with self.assertRaisesRegex(release.SourceError, "outside existing Git checkouts"):
            release.export(self.source, parent / "candidate")

    def test_rejects_symlinked_input_file_or_directory(self):
        outside = self.base / "external"
        outside.mkdir()
        (outside / "Main.swift").write_text("private")
        path = self.source / "Studio/Main.swift"
        path.unlink()
        path.symlink_to(outside / "Main.swift")
        with self.assertRaisesRegex(release.SourceError, "linked"):
            release.export(self.source, self.destination)
        path.unlink()
        path.parent.rmdir()
        path.parent.symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(release.SourceError, "linked"):
            release.export(self.source, self.destination)
        self.assertFalse(self.destination.exists())

    def test_rejects_noncanonical_and_private_path_records(self):
        for path in ("../a", "/outside", "a//b", "studio/main.swift", ".git/config",
                     "evidence/record.json", "build/secret." + "key", "Studio/.build/report.txt",
                     ".ENV.local"):
            with self.subTest(path=path):
                self.manifest(f"{path}\t0644\ttext")
                with self.assertRaises(release.SourceError):
                    release.export(self.source, self.destination)
                self.assertFalse(self.destination.exists())

    def test_rejects_credential_material_even_when_hash_pinned(self):
        data = b"-----BEGIN " + b"PRIVATE KEY-----\n" + b"A" * 32
        self.write("Studio/Bad.swift", data)
        self.manifest("Studio/Bad.swift\t0644\treviewed-text\t" + hashlib.sha256(data).hexdigest())
        with self.assertRaisesRegex(release.SourceError, "private PEM material"):
            release.export(self.source, self.destination)
        self.assertFalse(self.destination.exists())

    def test_rejects_bare_deployed_relay_hostname(self):
        data = b'let relayHost = "relay.private-sandbox.' + b'workers.dev"\n'
        self.write("Studio/Bad.swift", data)
        self.manifest("Studio/Bad.swift\t0644\ttext")
        with self.assertRaisesRegex(release.SourceError, "deployed relay hostname"):
            release.export(self.source, self.destination)
        self.assertFalse(self.destination.exists())

    def test_refuses_unknown_binary_and_requires_new_fingerprint(self):
        self.write("Studio/Bad.swift", bytes((0, 255, 12)))
        self.manifest("Studio/Bad.swift\t0644\ttext")
        with self.assertRaisesRegex(release.SourceError, "Non-UTF-8"):
            release.export(self.source, self.destination)
        self.manifest("Studio/Binary.der\t0644\tcertificate\t" + "a" * 64)
        self.write("Studio/Binary.der", b"changed bytes")
        with self.assertRaisesRegex(release.SourceError, "fingerprint changed"):
            release.export(self.source, self.destination)

    def test_pinned_binary_must_be_a_certificate(self):
        data = bytes((0x30, 1, 1))
        self.write("Studio/Binary.der", data)
        self.manifest("Studio/Binary.der\t0644\tcertificate\t" + hashlib.sha256(data).hexdigest())
        with self.assertRaisesRegex(release.SourceError, "Expected only X.509 certificate material"):
            release.export(self.source, self.destination)

    def test_only_the_clean_synthetic_jpeg_fixture_is_eligible(self):
        data = bytes.fromhex("ffd8ffe000104a46494600ffe1000a") + b"metadata" + bytes.fromhex("ffd9")
        digest = hashlib.sha256(data).hexdigest()
        self.manifest("Studio/Unreviewed.jpg\t0644\tfixture-jpeg\t" + digest)
        with self.assertRaisesRegex(release.SourceError, "invalid file rule"):
            release.export(self.source, self.destination)
        self.write(release.SYNTHETIC_CAMERA_FRAME, data)
        self.manifest(release.SYNTHETIC_CAMERA_FRAME + "\t0644\tfixture-jpeg\t" + digest)
        with self.assertRaisesRegex(release.SourceError, "metadata-bearing JPEG"):
            release.export(self.source, self.destination)

    def test_strips_image_metadata_and_verifier_rejects_it_reappearing(self):
        raw = release.PNG_SIGNATURE + chunk(b"IHDR", b"fixture")
        metadata = chunk(b"eXIf", b"private capture metadata")
        clean = raw + chunk(b"IEND")
        dirty = raw + metadata + chunk(b"IEND")
        self.write("Studio/Asset.png", dirty)
        self.manifest("Studio/Asset.png\t0644\tpng\t" + hashlib.sha256(clean).hexdigest())
        release.export(self.source, self.destination)
        target = self.destination / "Studio/Asset.png"
        self.assertEqual(clean, target.read_bytes())
        target.write_bytes(dirty)
        with self.assertRaisesRegex(release.SourceError, "Snapshot bytes"):
            release.verify(self.destination)

    def test_unrecognized_image_chunk_fails_closed(self):
        data = release.PNG_SIGNATURE + chunk(b"pRIV", b"unknown") + chunk(b"IEND")
        with self.assertRaisesRegex(release.SourceError, "Unexpected or corrupt"):
            release.clean_png(data, PurePosixPath("image.png"))


if __name__ == "__main__":
    unittest.main()
