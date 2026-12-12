"""Exercise the archive check with inert copies. No code paths send telemetry."""
import plistlib
import tempfile
import unittest
from pathlib import Path

import stage_usage_privacy as privacy


class PrivacyTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.app = Path(temporary.name) / "Studio.app"
        self.app.mkdir()
        self.manifest = self.app / privacy.SOURCE.name

    def configure(self, mode, platform="iphoneos"):
        info = {"StudioUsageSharingMode": mode, "DTPlatformName": platform}
        (self.app / "Info.plist").write_bytes(plistlib.dumps(info))
        privacy.stage(self.manifest, mode, platform, "Release")
        privacy.verify(self.app, mode)
        return plistlib.loads(self.manifest.read_bytes())

    def test_disabled_keeps_baseline_even_after_enabled_build(self):
        source = privacy.SOURCE.read_bytes()
        self.configure("production")
        self.assertEqual(self.configure("", "iphonesimulator"), plistlib.loads(source))
        self.assertEqual(self.configure("disabled"), plistlib.loads(source))
        self.assertEqual(privacy.SOURCE.read_bytes(), source)

    def test_archive_disclosure_matches_review(self):
        enabled = self.configure("production")
        original = plistlib.loads(privacy.SOURCE.read_bytes())
        rows = {row[privacy.TYPE].removeprefix(privacy.TYPE): row for row in enabled[privacy.TYPE + "s"]}
        self.assertEqual(len(rows), 5)
        self.assertEqual(enabled["NSPrivacyAccessedAPITypes"], original["NSPrivacyAccessedAPITypes"])
        self.assertFalse(enabled["NSPrivacyTracking"] or enabled["NSPrivacyTrackingDomains"])
        for category in ("DeviceID", "OtherUsageData", "ProductInteraction", "OtherDiagnosticData", "OtherDataTypes"):
            row = rows[category]
            self.assertEqual(row[privacy.TYPE + "Linked"], category != "OtherDataTypes")
            self.assertFalse(row[privacy.TYPE + "Tracking"])
            self.assertEqual(privacy.ANALYTICS in row[privacy.PURPOSE], category != "OtherDataTypes")
            self.assertEqual(privacy.TYPE + "PurposeAppFunctionality" in row[privacy.PURPOSE],
                             category in ("DeviceID", "OtherUsageData", "OtherDataTypes"))

    def test_unknown_or_ineligible_build_rejected(self):
        for mode, sdk, config in (("true", "iphoneos", "Release"), ("production", "iphonesimulator", "Release"),
                                  ("production", "iphoneos", "Debug"), ("local", "iphoneos", "Release")):
            with self.subTest(mode=mode, sdk=sdk, config=config), self.assertRaises(ValueError):
                privacy.stage(self.manifest, mode, sdk, config)
            self.assertFalse(self.manifest.exists())

    def test_held_archive_cannot_silently_enable_or_use_stale_manifest(self):
        self.configure("production")
        with self.assertRaises(ValueError):
            privacy.verify(self.app)
        self.manifest.write_bytes(privacy.SOURCE.read_bytes())
        with self.assertRaises(ValueError):
            privacy.verify(self.app, "production")
        self.configure("")
        with self.assertRaises(ValueError):
            privacy.verify(self.app, "production")

    def test_reject_rewriting_source(self):
        self.manifest.symlink_to(privacy.SOURCE)
        for path in (self.manifest, privacy.SOURCE):
            with self.assertRaises(ValueError):
                privacy.stage(path, "production", "iphoneos", "Release")
