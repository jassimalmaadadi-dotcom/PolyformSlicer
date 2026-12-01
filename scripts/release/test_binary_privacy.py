import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import zipfile

import check_binary_privacy as privacy


class BinaryPrivacyTests(unittest.TestCase):
    def archive(self, root, entries):
        path = root / "payload.zip"
        with zipfile.ZipFile(path, "w") as bundle:
            for name, data in entries:
                bundle.writestr(name, data)
        return path

    def test_utf16_path_across_chunk_boundary_and_safe_binary(self):
        marker = "build-fixture-name"
        with tempfile.TemporaryDirectory() as tmp:
            path = self.archive(Path(tmp), [("safe", b"abc"), ("program", b"x" * 31 + marker.encode("utf-16-le"))])
            with patch.object(privacy, "CHUNK", 32):
                self.assertEqual(privacy.scan(path, [marker]), (2, [(1, True, False)]))

    def test_member_name_and_key_are_flagged_without_echoing_values(self):
        kind = b"PRIVATE" + b" KEY"
        pem = b"-----BEGIN " + kind + b"-----\n" + b"A" * 64 + b"\n-----END " + kind + b"-----"
        with tempfile.TemporaryDirectory() as tmp:
            path = self.archive(Path(tmp), [("private-build/metadata", pem)])
            self.assertEqual(privacy.scan(path, ["private-build"]), (1, [(0, True, True)]))

    def test_empty_zip_and_incomplete_scan_never_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = self.archive(Path(tmp), [])
            with self.assertRaises(ValueError):
                privacy.scan(path, [])
            path = self.archive(Path(tmp), [("app", b"abc")])
            with patch.object(privacy, "MAX_BYTES", 2), self.assertRaises(ValueError):
                privacy.scan(path, [])
