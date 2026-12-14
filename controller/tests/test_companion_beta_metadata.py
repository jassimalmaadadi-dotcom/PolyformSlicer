"""Inspect the public Mac bundle template without requiring Swift or macOS."""
from pathlib import Path
import plistlib
import subprocess
import sys
import unittest

from controller.release_version import mac_companion_info, mac_distribution_name, validate_mac_release_info


class MacCompanionMetadataTests(unittest.TestCase):
    def test_packaging_refuses_old_or_noncustomer_bundle_before_signing(self):
        # Metadata only. No DNS lookup, signing tools or Keychain access.
        current = mac_companion_info("relay.polyform.qa")
        validate_mac_release_info(current)
        self.assertEqual(mac_distribution_name(current), "Polyform Slicer Companion 31.app")
        for old_build in ("28", "29", "30"):
            with self.subTest(old_build=old_build), self.assertRaises(ValueError):
                mac_distribution_name({**current, "CFBundleVersion": old_build})
        with self.assertRaises(ValueError):
            validate_mac_release_info([])
        for changed in ({"CFBundleVersion": "28"}, {"StudioSetupContextPath": "/tmp/context"},
                        {"CFBundleIdentifier": "org.example.Other"}, {"StudioRelayHost": None}):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                validate_mac_release_info({**current, **changed})
        for host in ("relay.example.test", "test.invalid", "relay.example.com", "example.net"):
            with self.subTest(host=host), self.assertRaisesRegex(ValueError, "test relay"):
                validate_mac_release_info(mac_companion_info(host))

    def test_active_bundle_declares_pairing_permissions_and_public_release(self):
        source = Path(__file__).resolve().parents[1] / "release_version.py"
        process = subprocess.run(
            [sys.executable, "-I", "-B", str(source), "--mac-info", "relay.example.test"],
            check=True, capture_output=True,
        )
        manifest = plistlib.loads(process.stdout)
        self.assertEqual(manifest["CFBundleIdentifier"], "org.polyform.Studio.ControllerPrinterLink")
        self.assertEqual(manifest["CFBundleExecutable"], "studio-printer-link")
        self.assertEqual(manifest["CFBundleName"], "Polyform Slicer Companion")
        self.assertEqual(manifest["CFBundleDisplayName"], "Polyform Slicer Companion")
        self.assertEqual(manifest["NSBonjourServices"], ["_studio-pair._tcp"])
        self.assertEqual(manifest["NSLocalNetworkUsageDescription"],
                         "Polyform Slicer Companion pairs with your iPhone or iPad and connects to your printer over your local network.")
        self.assertEqual(manifest["CFBundleShortVersionString"], "0.1.0")
        self.assertEqual(manifest["CFBundleVersion"], "31")
        self.assertEqual(manifest["LSMinimumSystemVersion"], "14.0")
        self.assertEqual(manifest["StudioReleaseDisplayVersion"], "v0.1 Beta")
        self.assertEqual(manifest["StudioRelayHost"], "relay.example.test")
        self.assertNotIn("StudioSetupContextPath", manifest)

        # The notice copied into the app must point to this exact build.
        build = manifest["CFBundleVersion"]
        notice = (source.parent / "printer-link" / "CORRESPONDING-SOURCE.md").read_text()
        self.assertIn(f"build {build},", notice)
        self.assertIn("https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/"
                      f"v1.1.4-companion.12476/Polyform-Slicer-Companion-macOS-build{build}-source.tar.gz`", notice)
        self.assertIn("private beta", notice)
        self.assertNotIn("[Download the source]", notice)
