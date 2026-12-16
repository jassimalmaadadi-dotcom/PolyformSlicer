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

    def git(self, *args, source=None):
        return subprocess.check_output([
            "git", "-C", str(source or self.source), "-c", "user.name=Test Fixture",
            "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", *args,
        ]).decode().strip()

    def write(self, relative, contents, source=None):
        path = (source or self.source) / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents)
        return path

    def commit(self, source=None):
        self.git("add", ".", source=source)
        self.git("commit", "-qm", "Synthetic resource fixture", source=source)
        return self.git("rev-parse", "HEAD", source=source)

    def p3c_fixture(self, *, invalid_path=False, missing_template=False):
        p3c = self.source.parent / "p3c-source"
        p3c.mkdir()
        self.git("init", "-q", source=p3c)
        self.write("LICENSE", b"Synthetic notice", p3c)
        base = {"version": "original", **{domain + "_list": [] for domain in stage.P3C_ROW_COUNTS}}
        base["filament_list"].extend([
            {"name": name, "sub_path": f"filament/{name}.json"} for name in ("Shared Base", "Shared Middle")
        ])
        self.write("resources/profiles/BBL/filament/Shared Base.json", b'{"name": "Shared Base", "value": "original"}\n')
        middle = b'{"name": "Shared Middle", "inherits": "Shared Base", "instantiation": "false"}\n'
        self.write("resources/profiles/BBL/filament/Shared Middle.json", middle)
        self.write("resources/profiles/BBL.json", json.dumps(base).encode())
        self.pin = self.commit()
        vendor = json.loads(json.dumps(base))
        vendor["version"] = "new"
        self.write("resources/profiles/BBL/filament/Shared Base.json",
                   b'{"name": "Shared Base", "value": "new"}\n', p3c)
        self.write("resources/profiles/BBL/filament/Shared Middle.json", middle, p3c)

        def add(domain, name, *, filename=None, **fields):
            folder = "machine" if domain == "machine_model" else domain
            sub_path = f"{folder}/{filename or name}.json"
            vendor[domain + "_list"].append({"name": name, "sub_path": sub_path})
            self.write("resources/profiles/BBL/" + sub_path, json.dumps({"name": name, **fields}).encode(), p3c)

        add("machine_model", stage.P3C_MODEL, model_id="N11")
        for size in stage.P3C_NOZZLES:
            add("machine", f"{stage.P3C_MODEL} {size} nozzle", printer_model=stage.P3C_MODEL, instantiation="true")
        for name in stage.P3C_TEMPLATES:
            add("machine", f"{stage.P3C_MODEL} 0.4 nozzle template {name}")
        for index in range(16):
            add("process", f"Process {index} @BBL P3C")
        add("filament", stage.P3C_SHARED_TEMPLATE, inherits="Missing Base" if missing_template else "Shared Middle")
        for index in range(139):
            add("filament", f"Material {index} @BBL P3C", include=[stage.P3C_SHARED_TEMPLATE])
        add("filament", "Bambu Support For PA/PET @BBL P3C", filename="Bambu Support For PA PET @BBL P3C")
        add("machine_model", "Unrelated Printer", model_id="N8")
        if invalid_path:
            vendor["process_list"][0]["sub_path"] = "process/../../Unrelated Printer.json"
        self.write("resources/profiles/BBL.json", json.dumps(vendor).encode(), p3c)
        self.write("resources/profiles/BBL/Bambu Lab P3C_cover.png", b"synthetic cover", p3c)
        self.write("resources/printers/N11.json",
                   b'{"00.00.00.00":{"display_name":"Bambu Lab P3C","model_id":"N11"}}', p3c)
        return p3c, self.commit(p3c)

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

    def test_p3c_overlay_adds_committed_presets_and_keeps_base_bytes(self):
        p3c, pin = self.p3c_fixture()
        self.write("resources/printers/N11.json", b"working-tree replacement", p3c)
        with patch.object(stage, "P3C_PROFILES_COMMIT", pin):
            self.assertEqual(stage.stage_source_resources(self.source, self.bundle, self.pin, p3c_source=p3c), 177)
            self.assertEqual(stage.verify_staged_profile_overlay(self.source, self.bundle, self.pin, p3c), 172)
        resources = self.bundle / "CoreResources"
        manifest = json.loads((resources / "manifest.json").read_bytes())
        self.assertEqual(manifest["source_commit"], self.pin)
        self.assertEqual(manifest["profile_overlay"]["source_commit"], pin)
        self.assertEqual(len(manifest["profile_overlay"]["added_files"]), 171)
        self.assertEqual((resources / "profiles/BBL/filament/Shared Base.json").read_bytes(),
                         b'{"name": "Shared Base", "value": "original"}\n')
        self.assertFalse((resources / "profiles/BBL/machine/Unrelated Printer.json").exists())
        model = json.loads((resources / "printers/N11.json").read_bytes())
        self.assertEqual(model["00.00.00.00"]["model_id"], "N11")
        vendor_data = (resources / "profiles/BBL.json").read_bytes()
        vendor = json.loads(vendor_data)
        self.assertEqual(vendor["version"], "original")
        self.assertEqual(vendor["machine_model_list"], [
            {"name": "Bambu Lab P3C", "sub_path": "machine/Bambu Lab P3C.json"},
        ])
        by_name = {row["name"]: row for row in vendor["filament_list"]}
        aliases = {name for name in by_name if name.startswith("Polyform P3C inherited ")}
        self.assertEqual(len(aliases), 2)
        filament_dir = resources / "profiles/BBL"
        template = json.loads((filament_dir / by_name[stage.P3C_SHARED_TEMPLATE]["sub_path"]).read_bytes())
        transitive_parent = template["inherits"]
        self.assertIn(transitive_parent, aliases)
        middle = json.loads((filament_dir / by_name[transitive_parent]["sub_path"]).read_bytes())
        self.assertEqual(middle["instantiation"], "false")
        self.assertIn(middle["inherits"], aliases - {transitive_parent})
        inherited = json.loads((filament_dir / by_name[middle["inherits"]]["sub_path"]).read_bytes())
        self.assertEqual(inherited["instantiation"], "false")
        self.assertEqual(inherited["value"], "new")
        self.assertEqual((filament_dir / "filament/Shared Middle.json").read_bytes(),
                         b'{"name": "Shared Middle", "inherits": "Shared Base", "instantiation": "false"}\n')
        self.assertEqual(len(manifest["profile_overlay"]["transformed_profiles"]), 3)
        self.assertEqual(manifest["files"]["profiles/BBL.json"], digest(vendor_data))
        (resources / "printers/N11.json").write_bytes(b"changed app resource")
        with patch.object(stage, "P3C_PROFILES_COMMIT", pin):
            with self.assertRaisesRegex(RuntimeError, "Staged P3C resource differs"):
                stage.verify_staged_profile_overlay(self.source, self.bundle, self.pin, p3c)

    def test_stock_updates_are_field_scoped_and_committed(self):
        source, _ = self.p3c_fixture()
        rel = "profiles/BBL/filament/Fixture.json"
        original = {"name": "Fixture", "inherits": "Stock", "filament_max_volumetric_speed": ["15"],
                    "filament_start_gcode": "unchanged", "default_filament_colour": ["#FFFFFF"]}
        self.write("resources/" + rel, json.dumps(original).encode())
        self.pin = self.commit()
        incoming = dict(original, filament_max_volumetric_speed=["18"], filament_start_gcode="other",
                        default_filament_colour=["#ABCDEF"])
        self.write("resources/" + rel, json.dumps(incoming).encode(), source)
        revision = self.commit(source)
        self.write("resources/" + rel, b"uncommitted", source)
        with patch.object(stage, "P3C_PROFILES_COMMIT", revision):
            stage.stage_source_resources(self.source, self.bundle, self.pin, p3c_source=source)
            resources = self.bundle / "CoreResources"
            updated = resources / rel
            self.assertEqual(json.loads(updated.read_bytes()), dict(original, filament_max_volumetric_speed=["18"]))
            manifest = json.loads((resources / "manifest.json").read_text())
            self.assertEqual(manifest["profile_overlay"]["stock_profile_fields"], {rel: ["filament_max_volumetric_speed"]})
            updated.write_bytes(b"stale")
            with self.assertRaisesRegex(RuntimeError, "Staged P3C resource differs"):
                stage.verify_staged_profile_overlay(self.source, self.bundle, self.pin, source)

    def test_profile_shape_mismatch_cannot_change_feed_count(self):
        source, _ = self.p3c_fixture()
        name = "resources/profiles/BBL/filament/Fixture.json"
        self.write(name, b'{"name":"Fixture","nozzle_temperature":["200"]}')
        self.pin = self.commit()
        self.write(name, b'{"name":"Fixture","nozzle_temperature":["210","200"]}', source)
        with patch.object(stage, "P3C_PROFILES_COMMIT", self.commit(source)):
            with self.assertRaisesRegex(RuntimeError, "Incompatible profile values"):
                stage.stage_source_resources(self.source, self.bundle, self.pin, p3c_source=source)

    def test_p3c_overlay_refuses_paths_outside_the_printer_namespace(self):
        p3c, pin = self.p3c_fixture(invalid_path=True)
        with patch.object(stage, "P3C_PROFILES_COMMIT", pin):
            with self.assertRaisesRegex(RuntimeError, "Unexpected P3C profile path"):
                stage.stage_source_resources(self.source, self.bundle, self.pin, p3c_source=p3c)
        self.assertFalse(self.bundle.exists())

    def test_p3c_overlay_refuses_a_missing_inheritance_dependency(self):
        p3c, pin = self.p3c_fixture(missing_template=True)
        with patch.object(stage, "P3C_PROFILES_COMMIT", pin):
            with self.assertRaisesRegex(RuntimeError, "Invalid P3C profile name or inheritance"):
                stage.stage_source_resources(self.source, self.bundle, self.pin, p3c_source=p3c)
        self.assertFalse(self.bundle.exists())
