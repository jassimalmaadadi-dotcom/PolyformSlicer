"""Offline upgrade admission uses temporary program files and no user profile."""
import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest import mock

from controller.windows import verify_previous as previous


class PreviousInstallTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.install = self.root / "installed"
        self.install.mkdir()
        self.app = self.install / "app"
        self.app.write_bytes(b"synthetic program")
        self.uninstall = self.install / "Uninstall.exe"
        self.uninstall.write_bytes(b"synthetic uninstaller")
        self.copy = self.root / "copied-uninstaller"
        self.copy.write_bytes(self.uninstall.read_bytes())
        self.manifest = self.install / "package-checksums.csv"
        self.manifest.write_text("Path,SHA-256\napp," + hashlib.sha256(self.app.read_bytes()).hexdigest() + "\n")
        values = (previous.digest(self.uninstall), previous.digest(self.manifest))
        patch = mock.patch.dict(previous.PUBLISHED, {"124.70": values, "124.71": values})
        patch.start()
        self.addCleanup(patch.stop)

    def accepted(self):
        return previous.verify("124.70", self.copy, self.manifest)

    def test_requires_a_known_version_and_matched_hashes(self):
        self.assertTrue(self.accepted())
        self.assertTrue(previous.verify("124.71", self.copy, self.manifest))
        self.assertFalse(previous.verify("124.73", self.copy, self.manifest))
        self.assertFalse(previous.verify("unknown", self.copy, self.manifest))
        self.copy.write_bytes(b"another uninstaller")
        self.assertFalse(self.accepted())

    def test_rejects_modified_or_missing_program_files(self):
        self.app.write_bytes(b"changed")
        self.assertFalse(self.accepted())
        self.app.unlink()
        self.assertFalse(self.accepted())

    def test_refuses_extra_content_without_removing_it(self):
        extra = self.install / "user-file"
        extra.write_text("keep")
        self.assertFalse(self.accepted())
        self.assertEqual(extra.read_text(), "keep")
        extra.unlink()
        extra.mkdir()
        self.assertFalse(self.accepted())
        self.assertTrue(extra.is_dir())

    def test_refuses_wrong_installed_uninstaller_or_manifest(self):
        self.uninstall.write_bytes(b"changed")
        self.assertFalse(self.accepted())
        self.uninstall.write_bytes(self.copy.read_bytes())
        self.manifest.write_text("Path,SHA-256\n")
        self.assertFalse(self.accepted())
