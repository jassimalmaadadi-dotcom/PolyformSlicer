"""Offline upgrade admission uses temporary program files and no user profile."""
import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest import mock

from controller.windows import build, verify_previous as previous


class ReleaseIdentityTests(unittest.TestCase):
    def test_installer_build_is_newer_than_every_published_predecessor(self):
        version, display = build.windows_release_version()
        revision = int(version.rsplit(".", 1)[1])
        self.assertEqual(revision, int(build.WINDOWS_BUILD.replace(".", "")))
        self.assertTrue(display.endswith(f"({build.WINDOWS_BUILD})"))
        for published in previous.PUBLISHED:
            self.assertGreater(revision, int(published.replace(".", "")))
        self.assertEqual(previous.PUBLISHED["124.73"], (
            "9a3e1494b8d758c42f891790b493282166d06fd3bd529350616db4c4689d274e",
            "5460b1783b3fb9f512d96750ca001bf29709e1bd994c64fa68aa849edcdf29f7",
        ))

        self.assertEqual(previous.PUBLISHED["124.74"], (
            "905ded052f59b2bf27216980926fd454bfafc9a320e855f7940f40732a70704f",
            "8854bb5a77e7213ca48b28288be45d6491e5fd2a6e207355a928fdba11d020d5",
        ))
        self.assertEqual(previous.PUBLISHED["124.75"], (
            "82bea1cd3ca68d28dc5a8722227fe21a159bca2f1fa2b693f6db461f13a17942",
            "ccfae04bc6d9ea4d8f0b74c9c08140dd3b15ed808862e22ecfcb64bc05e3ba93",
        ))
        self.assertNotIn(build.WINDOWS_BUILD, previous.PUBLISHED)

    def test_package_guide_and_ci_reference_the_same_release(self):
        version, display = build.windows_release_version()
        ci = (build.WINDOWS / "ci/verify-package.ps1").read_text(encoding="utf-8")
        source = (build.WINDOWS / "CORRESPONDING-SOURCE.md").read_text(encoding="utf-8")
        archive = f"download/{build.WINDOWS_TAG}/Polyform-Slicer-Companion-Windows-{build.WINDOWS_BUILD}-source.tar.gz"
        self.assertIn(display, source)
        self.assertIn(archive, source)
        self.assertIn(archive, ci)
        self.assertIn(f"'{version}'", ci)
        for name in ("INSTALLER.md", "README.md"):
            guide = (build.WINDOWS / name).read_text(encoding="utf-8")
            self.assertIn(display, guide)
            self.assertIn(f"download/{build.WINDOWS_TAG}/Polyform-Slicer-Companion-Windows-x64-Setup.exe", guide)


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

    def test_new_predecessor_requires_the_exact_build_73_pair_and_complete_tree(self):
        published = previous.PUBLISHED["124.73"]
        self.assertNotEqual(previous.PUBLISHED["124.71"], published)
        self.assertFalse(previous.verify("124.73", self.copy, self.manifest))
        with mock.patch.dict(previous.PUBLISHED, {"124.73": previous.PUBLISHED["124.71"]}):
            self.assertTrue(previous.verify("124.73", self.copy, self.manifest))
            self.app.write_bytes(b"altered")
            self.assertFalse(previous.verify("124.73", self.copy, self.manifest))

    def test_74_upgrade_requires_exact_pair_and_refuses_reinstall_or_downgrade(self):
        self.assertFalse(previous.verify("124.74", self.copy, self.manifest))
        with mock.patch.dict(previous.PUBLISHED, {"124.74": previous.PUBLISHED["124.71"]}):
            self.assertTrue(previous.verify("124.74", self.copy, self.manifest))
            for build_id in (build.WINDOWS_BUILD, "124.76"):
                self.assertFalse(previous.verify(build_id, self.copy, self.manifest))
            self.app.write_bytes(b"altered")
            self.assertFalse(previous.verify("124.74", self.copy, self.manifest))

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
