"""Inspect the public Mac bundle template without requiring Swift or macOS."""
from pathlib import Path
import plistlib
import subprocess
import sys
import unittest


class MacCompanionMetadataTests(unittest.TestCase):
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
        self.assertEqual(manifest["CFBundleVersion"], "27")
        self.assertEqual(manifest["StudioReleaseDisplayVersion"], "v0.1 Beta")
        self.assertEqual(manifest["StudioRelayHost"], "relay.example.test")
        self.assertNotIn("StudioSetupContextPath", manifest)


class WindowsCompanionMetadataTests(unittest.TestCase):
    def test_installer_and_launcher_version_tracks_the_desktop_release(self):
        from controller.windows.build import windows_release_version

        self.assertEqual(windows_release_version(), ("0.1.0.12471", "v0.1 Beta (124.71)"))
