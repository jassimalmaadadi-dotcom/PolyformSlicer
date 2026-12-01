"""Exercise the actual build.sh normalization block without Swift or a process."""
from pathlib import Path
import hashlib
import plistlib
import sys
import tempfile
import unittest
from unittest import mock


class PrinterLinkBundleLayoutTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="studio-trust-layout-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        package = Path(__file__).resolve().parents[1] / "printer-link"
        self.anchors = (package / "Resources/printer.cer").read_bytes()
        source = (package / "build.sh").read_text()
        self.code = source.split("<<'TRUST_LAYOUT'\n", 1)[1].split("\nTRUST_LAYOUT", 1)[0]
        self.bundle = self.root / "PrinterFileTransfer_CameraTrustPolicy.bundle"
        self.bundle.mkdir()

    def normalize(self):
        with mock.patch.object(sys, "argv", ["layout", str(self.bundle)]):
            exec(compile(self.code, "build.sh:TRUST_LAYOUT", "exec"), {"__name__": "__main__"})

    def test_flat_copy_becomes_one_standard_bundle_with_exact_anchor_bytes(self):
        (self.bundle / "printer.cer").write_bytes(self.anchors)
        self.normalize()
        anchors = list(self.bundle.rglob("printer.cer"))
        self.assertEqual(anchors, [self.bundle / "Contents/Resources/printer.cer"])
        self.assertEqual(anchors[0].read_bytes(), self.anchors)
        info = plistlib.loads((self.bundle / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundlePackageType"], "BNDL")
        before = {str(p.relative_to(self.bundle)): hashlib.sha256(p.read_bytes()).hexdigest()
                  for p in self.bundle.rglob("*") if p.is_file()}
        self.normalize()
        self.assertEqual(before, {str(p.relative_to(self.bundle)): hashlib.sha256(p.read_bytes()).hexdigest()
                                 for p in self.bundle.rglob("*") if p.is_file()})

    def test_flat_copy_with_extra_contents_or_wrong_pin_is_rejected(self):
        (self.bundle / "printer.cer").write_bytes(self.anchors)
        extra = self.bundle / "extra"; extra.write_bytes(b"unreviewed")
        with self.assertRaises(SystemExit): self.normalize()
        self.assertFalse((self.bundle / "Contents").exists())
        extra.unlink()
        (self.bundle / "printer.cer").write_bytes(b"changed")
        with self.assertRaises(SystemExit): self.normalize()
        self.assertFalse((self.bundle / "Contents").exists())

    def test_flat_certificate_alias_is_rejected_without_modifying_its_target(self):
        outside = self.root / "outside.cer"; outside.write_bytes(self.anchors)
        (self.bundle / "printer.cer").symlink_to(outside)
        with self.assertRaises(SystemExit): self.normalize()
        self.assertEqual(outside.read_bytes(), self.anchors)
        self.assertFalse((self.bundle / "Contents").exists())

    def test_bundle_alias_cannot_modify_the_original_flat_resource_directory(self):
        original = self.root / "original.bundle"; original.mkdir()
        (original / "printer.cer").write_bytes(self.anchors)
        self.bundle.rmdir()
        self.bundle.symlink_to(original, target_is_directory=True)
        with self.assertRaises(SystemExit): self.normalize()
        self.assertEqual(set(original.iterdir()), {original / "printer.cer"})
        self.assertEqual((original / "printer.cer").read_bytes(), self.anchors)
        self.assertFalse((original / "Contents").exists())
