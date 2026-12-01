"""Check that app resources come from the committed upstream tree."""
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parents[1]
with patch.object(sys, "path", [str(SCRIPTS), *sys.path]):
    spec = importlib.util.spec_from_file_location("stage_resources", SCRIPTS / "stage-resources.py")
    stage = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(stage)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class StageResourcesTests(unittest.TestCase):
    def setUp(self):
        storage = tempfile.TemporaryDirectory()
        self.addCleanup(storage.cleanup)
        scratch = storage.name
        self.source = Path(scratch) / "source"
        self.bundle = Path(scratch) / "Test.app"
        self.source.mkdir()
        self.git("init", "-q")
        self.write("LICENSE", b"Synthetic notice")
        self.write("resources/profiles/BBL.json", b"committed collection")
        self.write("resources/profiles/BBL/printed.json", b"committed profile")
        self.write("resources/calib/cube.stl", b"committed calibration")
        self.write("resources/cert/printer.cer", b"synthetic certificate fixture")
        self.pin = self.commit()
        pins = patch.object(stage, "PINNED_RESOURCES", {
            "cert/printer.cer": digest(b"synthetic certificate fixture"),
        })
        pins.start()
        self.addCleanup(pins.stop)

    def git(self, *args):
        return subprocess.check_output([
            "git", "-C", str(self.source), "-c", "user.name=Test Fixture",
            "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", *args,
        ]).decode().strip()

    def write(self, relative, contents):
        path = self.source / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents)
        return path

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "Synthetic resource fixture")
        return self.git("rev-parse", "HEAD")

    def test_committed_bytes_win_over_local_additions_and_replacements(self):
        self.write("resources/profiles/BBL/private.json", b"untracked fixture")
        self.write("resources/calib/local.3mf", b"untracked fixture")
        target = self.write("temporary", b"untracked replacement")
        profile = self.source / "resources/profiles/BBL/printed.json"
        profile.unlink()
        profile.symlink_to(target)
        self.assertEqual(stage.stage_source_resources(self.source, self.bundle, self.pin), 4)
        resources = self.bundle / "CoreResources"
        self.assertEqual((resources / "profiles/BBL/printed.json").read_bytes(), b"committed profile")
        self.assertFalse((resources / "profiles/BBL/private.json").exists())
        self.assertFalse((resources / "calib/local.3mf").exists())
        manifest = json.loads((resources / "manifest.json").read_bytes())
        self.assertEqual(manifest["source_commit"], self.pin)
        self.assertEqual(manifest["files"]["profiles/BBL/printed.json"], digest(b"committed profile"))
        self.assertEqual((self.bundle / "BambuStudio-LICENSE.txt").read_bytes(), b"Synthetic notice")

    def test_committed_symlink_is_refused(self):
        link = self.source / "resources/profiles/BBL/symlink.json"
        link.symlink_to("printed.json")
        pin = self.commit()
        with self.assertRaisesRegex(RuntimeError, "Expected regular file from pinned Bambu Studio source"):
            stage.stage_source_resources(self.source, self.bundle, pin)
        self.assertFalse(self.bundle.exists())

    def test_reused_build_with_extra_resource_is_refused(self):
        destination = self.bundle / "CoreResources"
        destination.mkdir(parents=True)
        stale = destination / "stale.json"
        stale.write_bytes(b"stale fixture")
        with self.assertRaisesRegex(RuntimeError, "Unexpected existing vendor resource"):
            stage.stage_source_resources(self.source, self.bundle, self.pin)
        self.assertEqual(stale.read_bytes(), b"stale fixture")
