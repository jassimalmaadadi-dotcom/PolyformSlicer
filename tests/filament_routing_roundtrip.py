#!/usr/bin/env python3
"""Exercise the real host profile/apply/3MF/slice path without printer transport."""
import argparse
import hashlib
import json
from pathlib import Path
import queue
import subprocess
import threading
import time
import zipfile

ROOT = Path(__file__).resolve().parents[2]
KEYS = ("filament_map", "filament_volume_map", "nozzle_volume_type", "extruder_nozzle_stats",
        "filament_extruder_variant", "filament_max_volumetric_speed", "printer_extruder_variant")
TRANSPORT_KEYS = ("print_host", "print_host_webui", "printhost_apikey", "printhost_cafile",
                  "printhost_password", "printhost_port", "printhost_user")


def persistent_config(config):
    # DocumentSession intentionally excludes printer credentials and the
    # archive-only nozzle stats compatibility copy. Check their content before
    # excluding them; every persistent setting still compares exactly.
    result = dict(config)
    for key in TRANSPORT_KEYS:
        assert not result.pop(key, ""), f"Unexpected transport setting: {key}"
    compatibility_stats = result.pop("extruder_nozzle_stats_new", "")
    assert not compatibility_stats or compatibility_stats == result["extruder_nozzle_stats"]
    return result


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


class Host:
    def __init__(self, output):
        self.output = output
        self.log = (output / "host.log").open("w")
        self.commands = (output / "commands.ndjson").open("w")
        self.process = subprocess.Popen([str(ROOT / "experiments/e0/build/oracle-pristine-macos/StudioHost"),
            str(ROOT / "source/BambuStudio/resources"), str(output / "workspace")],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log, text=True, bufsize=1)
        self.rows = queue.Queue()
        def read():
            for line in self.process.stdout:
                try:
                    row = json.loads(line)
                    if isinstance(row, dict) and "success" in row:
                        self.rows.put(row)
                except ValueError:
                    pass
            self.rows.put(RuntimeError("Host closed stdout"))
        threading.Thread(target=read, daemon=True).start()

    def command(self, command, success=True, **fields):
        request = {"command": command, "mesh": False, **fields}
        text = json.dumps(request) + "\n"
        self.commands.write(text); self.commands.flush()
        self.process.stdin.write(text); self.process.stdin.flush()
        row = self.rows.get(timeout=240)
        if isinstance(row, Exception):
            raise row
        if row["success"] != success:
            raise AssertionError(f"{command}: {row.get('error', row)}")
        return row

    def close(self):
        self.process.stdin.close()
        try:
            code = self.process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            code = self.process.wait(timeout=15)
        self.log.close(); self.commands.close()
        return code


def assert_manual_routes(routing, selection):
    assert routing["manual_assignments_verified"]
    assert routing["checked_layer_assignments"] > 0 and routing["checked_extrusion_moves"] > 0
    for material in routing["completed"]:
        index = material["material"] - 1
        assert all(nozzle["logical_extruder"] == selection["filament_map"][index] and nozzle["volume_type"] == selection["filament_volume_map"][index] for nozzle in material["nozzles"])

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    binary = ROOT / "experiments/e0/build/oracle-pristine-macos/StudioHost"
    sources = sorted((ROOT / "native/core").glob("*"))
    hashes = {str(p.relative_to(ROOT)): digest(p) for p in sources if p.is_file()}
    report = {"success": False, "host_sha256": digest(binary), "source_hashes": hashes, "cases": []}
    host = Host(output)
    start = time.monotonic()
    try:
        host.command("open", path=str(ROOT / "native/fixtures/painted-two-material-bridge.3mf"))
        base = {"printer": "Bambu Lab H2C 0.4 nozzle", "process": "0.20mm Standard @BBL H2C",
                "filaments": ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"],
                "filament_map_mode": "Manual", "filament_map": [1, 2], "filament_volume_map": [0, 1],
                "nozzle_configuration": [[{"volume_type": 0, "count": 1}], [{"volume_type": 1, "count": 6}]]}
        variants = [("standard-high", base)]
        mixed = json.loads(json.dumps(base))
        mixed["filament_map"] = [2, 2]
        mixed["nozzle_configuration"][1] = [{"volume_type": 0, "count": 2}, {"volume_type": 1, "count": 4}]
        variants.append(("mixed-right", mixed))
        e3d = json.loads(json.dumps(base))
        e3d["filament_volume_map"] = [5, 1]
        e3d["nozzle_configuration"][0] = [{"volume_type": 5, "count": 1}]
        variants.append(("e3d-left", e3d))
        tpu = {"printer": "Bambu Lab H2D 0.4 nozzle", "process": "0.20mm Standard @BBL H2D",
               "filaments": ["Bambu TPU 95A @BBL H2D", "Bambu TPU 95A @BBL H2D"],
               "filament_map_mode": "Manual", "filament_map": [2, 2], "filament_volume_map": [3, 3],
               "nozzle_configuration": [[{"volume_type": 0, "count": 1}], [{"volume_type": 3, "count": 1}]]}
        variants.append(("tpu-h2d-right", tpu))
        zero_hybrid = json.loads(json.dumps(base))
        zero_hybrid["filament_volume_map"] = [0, 0]
        zero_hybrid["nozzle_volume_types"] = [0, 2]
        zero_hybrid["nozzle_configuration"][1] = [{"volume_type": 0, "count": 6}, {"volume_type": 1, "count": 0}, {"volume_type": 5, "count": 0}]
        variants.append(("hybrid-zero-placeholders", zero_hybrid))
        inactive = json.loads(json.dumps(base))
        inactive["filament_map"] = [2, 2]; inactive["filament_volume_map"] = [1, 1]
        inactive["nozzle_volume_types"] = [0, 1]
        inactive["nozzle_configuration"][0] = [{"volume_type": 0, "count": 0}, {"volume_type": 1, "count": 0}]
        variants.append(("inactive-concrete-left", inactive))
        for label, selection in variants:
            applied = host.command("profiles", selection=selection)
            config = host.command("config")["config"]
            assert config["filament_volume_map"] == ",".join(map(str, selection["filament_volume_map"]))
            assert config["filament_map"] == ",".join(map(str, selection["filament_map"]))
            revision = applied["document"]["revision"]
            rejected = json.loads(json.dumps(selection)); rejected["filament_volume_map"] = [0]
            host.command("profiles", success=False, selection=rejected)
            assert host.command("config")["config"] == config
            assert host.command("snapshot")["document"]["revision"] == revision
            sliced = host.command("slice", workers=2, output_directory=str(output / (label + "-before")))
            assert Path(sliced["gcode_path"]).is_file()
            assert_manual_routes(sliced["report"]["routing"], selection)
            project = output / (label + ".3mf")
            host.command("save", path=str(project))
            host.command("open", path=str(project))
            reopened = host.command("config")["config"]
            assert persistent_config(reopened) == persistent_config(config), f"{label}: saved/reopened persistent config differs"
            host.command("profiles", selection=applied["profile"]["selection"])
            assert host.command("config")["config"] == config, f"{label}: reapply changed config"
            resliced = host.command("slice", workers=2, output_directory=str(output / (label + "-after")))
            assert Path(resliced["gcode_path"]).is_file()
            assert_manual_routes(resliced["report"]["routing"], selection)
            report["cases"].append({"name": label, "passed": True, "config": {k: config.get(k) for k in KEYS},
                "project_sha256": digest(project), "before_gcode_sha256": digest(Path(sliced["gcode_path"])),
                "after_gcode_sha256": digest(Path(resliced["gcode_path"])),
                "actual_routing": sliced["report"]["routing"],
                "checks": ["actual completed layer and extrusion material routing", "apply", "reject retains config and revision", "slice", "save", "reopen exact persistent config", "reapply exact config", "reslice"],
                "export_normalization": [*TRANSPORT_KEYS, "extruder_nozzle_stats_new"]})
            (output / "routing-roundtrip.json").write_text(json.dumps(report, indent=2) + "\n")
        report["blocked_imports"] = []
        blocked_fixtures = [(name, ROOT / "native/Studio/Tests/RoutingFixtures" / (name + ".3mf"))
                            for name in ("unknown-flow", "unsafe-inactive-hybrid", "mismatched-flow")]
        for name, key, value in [
            ("mismatched-material-variant", "filament_extruder_variant", ["Direct Drive Standard", "Direct Drive Standard"]),
            ("mismatched-process-variant", "print_extruder_variant", ["Direct Drive Standard", "Direct Drive Standard"]),
            ("swapped-printer-identities", "printer_extruder_id", ["2", "1"])
        ]:
            fixture = output / (name + ".3mf")
            with zipfile.ZipFile(output / "standard-high.3mf") as source, zipfile.ZipFile(fixture, "w", compression=zipfile.ZIP_DEFLATED) as target:
                for entry in source.infolist():
                    data = source.read(entry.filename)
                    if entry.filename == "Metadata/project_settings.config":
                        settings = json.loads(data); settings[key] = value; data = json.dumps(settings).encode()
                    target.writestr(entry, data)
            blocked_fixtures.append((name, fixture))
        for name, fixture in blocked_fixtures:
            host.command("open", path=str(fixture))
            before = host.command("config")["config"]
            blocked = host.command("slice", success=False, workers=2, output_directory=str(output / (name + "-blocked")))
            assert blocked.get("error"), "Blocked slice must report why routing needs review"
            assert not (output / (name + "-blocked") / "slice.gcode").exists()
            saved = output / (name + "-retained.3mf")
            host.command("save", path=str(saved))
            host.command("open", path=str(saved))
            assert persistent_config(host.command("config")["config"]) == persistent_config(before)
            host.command("slice", success=False, workers=2, output_directory=str(output / (name + "-reopened-blocked")))
            report["blocked_imports"].append({"name": name, "passed": True, "error": blocked["error"],
                "checks": ["open", "reject slice without G-code", "save", "reopen exact persistent config", "reject slice after reopen"]})
        legacy = output / "legacy-concrete.3mf"
        with zipfile.ZipFile(output / "standard-high.3mf") as source, zipfile.ZipFile(legacy, "w", compression=zipfile.ZIP_DEFLATED) as target:
            for entry in source.infolist():
                data = source.read(entry.filename)
                if entry.filename == "Metadata/project_settings.config":
                    settings = json.loads(data)
                    settings["extruder_nozzle_stats"] = []; settings["extruder_nozzle_stats_new"] = []
                    data = json.dumps(settings).encode()
                target.writestr(entry, data)
        host.command("open", path=str(legacy))
        legacy_config = host.command("config")["config"]
        assert legacy_config["extruder_nozzle_stats"] == ""
        host.command("slice", workers=2, output_directory=str(output / "legacy-before"))
        host.command("save", path=str(output / "legacy-retained.3mf"))
        host.command("open", path=str(output / "legacy-retained.3mf"))
        assert persistent_config(host.command("config")["config"]) == persistent_config(legacy_config)
        host.command("slice", workers=2, output_directory=str(output / "legacy-after"))
        report["legacy_concrete"] = {"passed": True, "flow": legacy_config["filament_volume_map"],
            "checks": ["open empty legacy stats", "slice concrete modes", "save", "reopen preserves empty stats", "reslice"]}
        host.command("profiles", selection={"printer": "Bambu Lab X1 Carbon 0.4 nozzle", "process": "0.20mm Standard @BBL X1C", "filaments": ["Generic PLA"]})
        tetrahedron = output / "legacy-single.obj"
        tetrahedron.write_text("o LegacyTetrahedron\nv 30 30 0\nv 35 30 0\nv 30 35 0\nv 30 30 5\nf 1 3 2\nf 1 2 4\nf 1 4 3\nf 2 3 4\n")
        host.command("open", path=str(tetrahedron))
        single_base = output / "single-base.3mf"
        host.command("save", path=str(single_base))
        removed = ["extruder_type", "nozzle_volume_type", "default_nozzle_volume_type", "extruder_variant_list", "extruder_max_nozzle_count",
                   "extruder_nozzle_stats", "extruder_nozzle_stats_new", "printer_extruder_id", "printer_extruder_variant",
                   "print_extruder_id", "print_extruder_variant", "filament_extruder_variant", "filament_self_index", "filament_map", "filament_volume_map"]
        older_single = output / "older-single.3mf"
        with zipfile.ZipFile(single_base) as source, zipfile.ZipFile(older_single, "w", compression=zipfile.ZIP_DEFLATED) as target:
            for entry in source.infolist():
                data = source.read(entry.filename)
                if entry.filename == "Metadata/project_settings.config":
                    settings = json.loads(data)
                    for key in removed:
                        settings.pop(key, None)
                    data = json.dumps(settings).encode()
                target.writestr(entry, data)
        host.command("open", path=str(older_single))
        older_config = host.command("config")["config"]
        assert "extruder_variant_list" not in older_config and older_config["nozzle_volume_type"] == "Standard"
        host.command("slice", workers=2, output_directory=str(output / "older-single-before"))
        host.command("save", path=str(output / "older-single-retained.3mf"))
        host.command("open", path=str(output / "older-single-retained.3mf"))
        assert persistent_config(host.command("config")["config"]) == persistent_config(older_config)
        host.command("slice", workers=2, output_directory=str(output / "older-single-after"))
        report["legacy_single_standard"] = {"passed": True, "removed_metadata": removed,
            "checks": ["open older single-nozzle defaults", "slice exact Standard identities", "save", "reopen exact persistent config", "reslice"]}
        assert hashes == {str(p.relative_to(ROOT)): digest(p) for p in sources if p.is_file()}, "Core source changed during test"
        assert report["host_sha256"] == digest(binary), "Host binary changed during test"
        report["success"] = True
    except Exception as error:
        report["error"] = str(error)
    finally:
        report["host_exit_code"] = host.close()
        report["elapsed_seconds"] = round(time.monotonic() - start, 2)
        report["success"] = report["success"] and report["host_exit_code"] == 0
        (output / "routing-roundtrip.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({"success": report["success"], "error": report.get("error"), "cases": len(report["cases"]), "receipt": str(output / "routing-roundtrip.json")}))
    return 0 if report["success"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
