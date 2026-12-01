#!/usr/bin/env python3
"""Real completed routing and source-supported plate persistence regressions."""
import argparse, copy, hashlib, json, time, zipfile
from pathlib import Path
from filament_routing_roundtrip import Host, ROOT, persistent_config, digest, assert_manual_routes


def rewrite(source, target, settings=None, plate_metadata=""):
    with zipfile.ZipFile(source) as src, zipfile.ZipFile(target, "w", compression=zipfile.ZIP_DEFLATED) as out:
        for entry in src.infolist():
            data = src.read(entry.filename)
            if entry.filename == "Metadata/project_settings.config" and settings:
                values = json.loads(data); values.update(settings); data = json.dumps(values).encode()
            if entry.filename == "Metadata/model_settings.config" and plate_metadata:
                data = data.decode().replace("<plate>", "<plate>" + plate_metadata, 1).encode()
            out.writestr(entry, data)


def main():
    parser = argparse.ArgumentParser(description=__doc__); parser.add_argument("--output", type=Path, required=True)
    out = parser.parse_args().output.resolve(); out.mkdir(parents=True, exist_ok=False)
    report = {"success": False, "cases": [], "host_sha256": digest(ROOT / "experiments/e0/build/oracle-pristine-macos/StudioHost")}
    host = Host(out); start = time.monotonic()
    def record(name, **details):
        report["cases"].append({"name": name, "passed": True, **details})
        (out / "mode-tests.json").write_text(json.dumps(report, indent=2) + "\n")
    def slice_case(name, selection=None, success=True):
        result = host.command("slice", success=success, workers=2, output_directory=str(out / name))
        if success:
            routing = result["report"]["routing"]
            if selection: assert_manual_routes(routing, selection)
            return routing
        assert not (out / name / "slice.gcode").exists()
        return result["error"]
    try:
        host.command("open", path=str(ROOT / "native/fixtures/painted-two-material-bridge.3mf"))
        base = {"printer": "Bambu Lab H2C 0.4 nozzle", "process": "0.20mm Standard @BBL H2C",
                "filaments": ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"],
                "filament_map": [2, 2], "filament_volume_map": [0, 1], "filament_map_mode": "Auto For Flush",
                "nozzle_configuration": [[{"volume_type": 0, "count": 1}], [{"volume_type": 0, "count": 2}, {"volume_type": 1, "count": 4}]]}
        composed = host.command("profiles", selection=base)["profile"]["selection"]
        before = host.command("config")
        actual = slice_case("automatic")
        assert actual["mode"] == "Auto For Flush" and not actual["manual_assignments_verified"]
        assert actual["authoring_filament_map"] == [2, 2]
        assert actual["differs_from_authoring_seeds"], "Fixture must reproduce intentional Auto regrouping"
        assert host.command("config") == before, "Auto slice changed authoring settings"
        auto_project = out / "auto.3mf"; host.command("save", path=str(auto_project)); host.command("open", path=str(auto_project))
        assert persistent_config(host.command("config")["config"]) == persistent_config(before["config"])
        record("automatic preserves authoring seeds and reports different actual groups", routing=actual)

        empty_plate = out / "empty-plate-routes.3mf"
        rewrite(auto_project, empty_plate, plate_metadata='<metadata key="filament_map_mode" value="Manual"/><metadata key="filament_maps" value=""/><metadata key="filament_volume_maps" value=""/>')
        host.command("open", path=str(empty_plate)); empty_config = host.command("config")
        assert empty_config["routing"]["effective_config"]["filament_map"] == "2,2"
        assert empty_config["routing"]["effective_config"]["filament_volume_map"] == "0,1"
        inherited = copy.deepcopy(composed); inherited["filament_map_mode"] = "Manual"
        slice_case("empty-plate-inherited", inherited)
        host.command("save", path=str(out / "empty-plate-retained.3mf"))
        record("Source empty plate map semantics inherit global assignments and remain saveable")

        stable = host.command("snapshot")["document"]; stable_config = host.command("config")
        for name, metadata in [
            ("future-mode", '<metadata key="filament_map_mode" value="Future grouping"/>'),
            ("empty-mode", '<metadata key="filament_map_mode" value=""/>'),
            ("truncated-map", '<metadata key="filament_maps" value="2x 2"/>'),
            ("negative-map", '<metadata key="filament_maps" value="-1 2"/>'),
            ("overflow-map", '<metadata key="filament_maps" value="9999999999999999999999999 2"/>'),
            ("short-map", '<metadata key="filament_maps" value="2"/>'),
            ("clamped-flow", '<metadata key="filament_volume_maps" value="5 1"/>'),
            ("negative-flow", '<metadata key="filament_volume_maps" value="-1 1"/>'),
            ("duplicate-mode", '<metadata key="filament_map_mode" value="Manual"/><metadata key="filament_map_mode" value="Auto For Flush"/>')]:
            fixture = out / (name + ".3mf"); rewrite(auto_project, fixture, plate_metadata=metadata)
            before_hash = digest(fixture)
            host.command("open", success=False, path=str(fixture))
            assert host.command("snapshot")["document"] == stable
            assert host.command("config") == stable_config and digest(fixture) == before_hash
        legacy_mode = out / "legacy-auto-mode.3mf"
        rewrite(auto_project, legacy_mode, plate_metadata='<metadata key="filament_map_mode" value="Auto"/>')
        host.command("open", path=str(legacy_mode)); assert host.command("config")["routing"]["plate_overrides"] == {}
        host.command("save", path=str(out / "legacy-auto-mode-retained.3mf"))
        record("Lossy unknown malformed clamped and duplicate plate routing imports reject atomically; legacy Auto inherits")

        # Source-supported plate overrides preserve unrelated metadata.
        plate = out / "plate.3mf"
        rewrite(auto_project, plate, plate_metadata='<metadata key="bed_type" value="High Temp Plate"/><metadata key="spiral_mode" value="false"/>')
        host.command("open", path=str(plate)); host.command("settings", values={"layer_height": "0.24"})
        before = host.command("config"); global_before = before["config"]
        assert before["routing"]["plate_overrides"]["curr_bed_type"] == "High Temp Plate"
        custom = copy.deepcopy(composed); custom["filament_map_mode"] = "Manual"
        host.command("routing", selection=custom)
        after = host.command("config")
        assert after["config"] == global_before
        for key, value in before["routing"]["plate_overrides"].items(): assert after["routing"]["plate_overrides"][key] == value
        assert after["routing"]["plate_overrides"]["filament_map_mode"] == "Manual"
        actual = slice_case("custom-right", custom)
        assert host.command("config")["config"] == global_before
        host.command("undo"); assert host.command("config") == before
        host.command("redo"); assert host.command("config") == after
        custom_project = out / "custom.3mf"; host.command("save", path=str(custom_project)); host.command("open", path=str(custom_project))
        reopened = host.command("config")
        assert persistent_config(reopened["config"]) == persistent_config(global_before)
        assert reopened["routing"] == after["routing"]
        slice_case("custom-right-reopened", custom)
        with zipfile.ZipFile(custom_project) as z:
            xml = z.read("Metadata/model_settings.config").decode()
            assert 'key="filament_map_mode" value="Manual"' in xml
        record("Custom active plate actual groups save reopen undo redo preserve globals and unrelated plate metadata", routing=actual)

        # Flow changes require a new preset row only in private effective config.
        changed = copy.deepcopy(custom); changed["filament_volume_map"] = [1, 0]
        before = host.command("config"); host.command("routing", selection=changed)
        changed_config = host.command("config")
        assert changed_config["config"] == before["config"]
        assert changed_config["routing"]["effective_config"]["filament_extruder_variant"] != before["routing"]["effective_config"]["filament_extruder_variant"]
        assert set(changed_config["routing"]["plate_overrides"]) <= {"curr_bed_type", "spiral_mode", "filament_map_mode", "filament_map", "filament_volume_map"}
        actual = slice_case("changed-flow", changed)
        flow_project = out / "changed-flow.3mf"; host.command("save", path=str(flow_project)); host.command("open", path=str(flow_project))
        assert host.command("config")["routing"] == changed_config["routing"]
        slice_case("changed-flow-reopened", changed)
        record("Changed active Custom flow derives exact private preset rows without nonstandard plate metadata", routing=actual)

        # Generic profile Apply retains routing scope and unrelated numeric edits.
        host.command("profiles", selection=changed, preserve_routing_scope=True, apply_active_routing=False)
        profile_config = host.command("config")
        assert profile_config["config"] == changed_config["config"], {key: [changed_config["config"].get(key), profile_config["config"].get(key)] for key in set(changed_config["config"]) | set(profile_config["config"]) if changed_config["config"].get(key) != profile_config["config"].get(key)}
        assert profile_config["routing"] == changed_config["routing"]
        revision = host.command("snapshot")["document"]["revision"]
        invalid = copy.deepcopy(changed); invalid["filament_volume_map"] = [1]
        host.command("routing", success=False, selection=invalid)
        for bad_revision in [-1, "old", 1.5, 18446744073709551615]:
            host.command("routing", success=False, selection=changed, expected_revision=bad_revision)
        different = copy.deepcopy(changed); different["process"] = "0.16mm Optimal @BBL H2C"
        host.command("routing", success=False, selection=different)
        assert host.command("snapshot")["document"]["revision"] == revision
        assert host.command("config") == profile_config
        record("Profile apply retains scope and rejected routing retains exact revision config and plate state")

        # Adding a material keeps existing global seeds distinct from plate
        # Custom routes and retains purge cells despite the new matrix stride.
        host.command("settings", values={"flush_volumes_matrix": "0,123,234,0,0,345,456,0"})
        before_append = host.command("config")
        appended = copy.deepcopy(changed); appended["filaments"].append("Generic PLA @BBL H2C 0.4 nozzle")
        appended["filament_map"].append(1); appended["filament_volume_map"].append(0)
        host.command("profiles", selection=appended, preserve_routing_scope=True, apply_active_routing=True)
        grown = host.command("config")
        assert grown["config"]["filament_volume_map"] == "0,1,0"
        assert grown["routing"]["effective_config"]["filament_volume_map"] == "1,0,0"
        matrix = list(map(float, grown["config"]["flush_volumes_matrix"].split(",")))
        assert [matrix[i] for i in [0, 1, 3, 4, 9, 10, 12, 13]] == [0, 123, 234, 0, 0, 345, 456, 0]
        slice_case("appended-material", appended)
        host.command("save", path=str(out / "appended-material.3mf")); host.command("open", path=str(out / "appended-material.3mf"))
        assert host.command("config")["routing"] == grown["routing"]
        record("Appended material preserves global prefix plate Custom routes and existing purge cells across save reopen")
        shrunk = copy.deepcopy(appended)
        for key in ["filaments", "filament_map", "filament_volume_map"]: shrunk[key].pop(0)
        host.command("profiles", selection=shrunk, preserve_routing_scope=True, apply_active_routing=True)
        assert host.command("config")["config"]["filament_map"] == "2,1", "Shrink must not copy the removed slot's global prefix"
        assert host.command("config")["config"]["filament_volume_map"] == "0,0"
        host.command("open", path=str(flow_project))

        # Restore Auto by explicit plate choice. Global mode stays unchanged.
        automatic = copy.deepcopy(changed); automatic["filament_map_mode"] = "Auto For Flush"
        host.command("routing", selection=automatic)
        assert host.command("config")["config"] == changed_config["config"]
        auto_again = slice_case("auto-again")
        record("Explicit Auto plate choice preserves global mode and uses retained global variants", routing=auto_again)

        # A source-preserved global Nozzle Manual import remains distinct.
        nozzle = copy.deepcopy(composed); nozzle["filament_map_mode"] = "Nozzle Manual"; nozzle["filament_nozzle_map"] = [7, 9]
        host.command("open", path=str(auto_project)); host.command("profiles", selection=nozzle)
        actual = slice_case("nozzle-manual", nozzle)
        saved = out / "nozzle-manual.3mf"; host.command("save", path=str(saved)); host.command("open", path=str(saved))
        assert host.command("config")["config"]["filament_nozzle_map"] == "7,9"
        slice_case("nozzle-manual-reopened", nozzle)
        record("Individual nozzle mode and original IDs survive save reopen with completed partition verification", routing=actual)

        # Auto seed disagreement is not corruption. Separate authoring from work.
        seeds = out / "auto-seeds.3mf"; rewrite(auto_project, seeds, settings={"filament_map": ["2", "1"], "filament_volume_map": ["1", "0"]})
        host.command("open", path=str(seeds)); before = host.command("config")
        actual = slice_case("seed-disagreement")
        assert actual["authoring_filament_map"] == [2, 1] and actual["working_filament_map"] == [1, 2]
        assert host.command("config") == before
        record("Imported Auto seed disagreement derives private work and preserves authoring", routing=actual)

        # Convenience requires live material context; preserve/save while gated.
        convenience = out / "convenience.3mf"; rewrite(auto_project, convenience, settings={"filament_map_mode": "Auto For Match"})
        host.command("open", path=str(convenience)); before = host.command("config")
        error = slice_case("convenience-blocked", success=False)
        assert "filaments loaded in the printer" in error
        host.command("save", path=str(out / "convenience-retained.3mf")); assert host.command("config") == before
        record("Convenience mode preserved and explicitly gated without synchronized context", error=error)
        # Reviewer regressions: unused short IDs and implicit legacy counts.
        legacy = out / "legacy-unused-ids.3mf"
        rewrite(auto_project, legacy, settings={"filament_nozzle_map": ["1"], "extruder_nozzle_stats": [], "extruder_nozzle_stats_new": [], "nozzle_volume_type": ["Standard", "High Flow"], "filament_map": ["1", "2"]})
        # The base mixed table has extra unused rows, supported by strict identities.
        host.command("open", path=str(legacy)); before = host.command("config")
        legacy_selection = copy.deepcopy(composed); legacy_selection["filament_map"] = [1, 2]
        legacy_selection["filament_map_mode"] = "Manual"; legacy_selection["filament_nozzle_map"] = [1]
        legacy_selection["nozzle_volume_types"] = [0, 1]
        legacy_selection["nozzle_configuration"] = [[{"volume_type": 0, "count": 1}], [{"volume_type": 1, "count": 1}]]
        host.command("routing", selection=legacy_selection)
        assert host.command("config")["config"] == before["config"]
        assert host.command("config")["routing"]["effective_config"]["filament_nozzle_map"] == "1"
        slice_case("legacy-mode-change", legacy_selection)
        host.command("save", path=str(out / "legacy-retained.3mf"))
        record("Legacy implicit counts and short unused nozzle ID map allow mode-only edit without authoring normalization")

        # Invalid global Manual routes need explicit repair; valid Auto cannot enter.
        host.command("open", path=str(ROOT / "native/Studio/Tests/RoutingFixtures/mismatched-flow.3mf"))
        before = host.command("config"); assert before["routing"]["global_requires_repair"]
        revision = host.command("snapshot")["document"]["revision"]
        repaired = copy.deepcopy(composed); repaired["filament_map_mode"] = "Manual"
        host.command("profiles", selection=repaired, preserve_routing_scope=True, apply_active_routing=True,
                     repair_invalid_routing=True, expected_revision=revision + 1, success=False)
        assert host.command("config") == before
        host.command("profiles", selection=repaired, preserve_routing_scope=True, apply_active_routing=True,
                     repair_invalid_routing=True, expected_revision=revision)
        assert not host.command("config")["routing"]["global_requires_repair"]
        slice_case("repaired-manual", repaired)
        host.command("save", path=str(out / "repaired-manual.3mf")); host.command("open", path=str(out / "repaired-manual.3mf"))
        slice_case("repaired-manual-reopened", repaired)
        host.command("open", path=str(auto_project)); before = host.command("config"); revision = host.command("snapshot")["document"]["revision"]
        host.command("profiles", selection=repaired, preserve_routing_scope=True, apply_active_routing=True,
                     repair_invalid_routing=True, expected_revision=revision, success=False)
        assert host.command("config") == before and host.command("snapshot")["document"]["revision"] == revision
        record("Explicit invalid-global repair checks precondition and revision then survives save reopen; valid Auto repair rejected")
        host.command("settings", values={"wall_loops": "5", "filament_max_volumetric_speed": "17,19", "curr_bed_type": "Cool Plate"})
        before = host.command("config")
        material_change = copy.deepcopy(composed); material_change["filaments"][0] = "Bambu PLA Basic @BBL H2C"
        host.command("profiles", selection=material_change, preserve_routing_scope=True, apply_active_routing=False)
        changed_profile = host.command("config")
        assert changed_profile["config"]["wall_loops"] == "5"
        assert changed_profile["config"]["curr_bed_type"] == "Cool Plate"
        assert changed_profile["config"]["filament_max_volumetric_speed"].split(",")[1] == "19"
        assert changed_profile["config"]["filament_max_volumetric_speed"].split(",")[0] != "17"
        assert changed_profile["routing"]["plate_overrides"] == before["routing"]["plate_overrides"]
        record("Changing one material preserves selected global bed process override and unchanged material override")

        # Raw all-flow preset authoring is not yet represented. Even with a
        # different flow available on the other head, retained rows constrain
        # printable flows and completed routing must use those exact variants.
        unsupported = copy.deepcopy(composed); unsupported["filament_volume_map"] = [0, 0]
        unsupported["nozzle_volume_types"] = [1, 0]
        unsupported["nozzle_configuration"] = [[{"volume_type": 1, "count": 1}], [{"volume_type": 0, "count": 6}]]
        host.command("profiles", selection=unsupported)
        before = host.command("config")
        actual = slice_case("auto-retained-variants")
        assert all(nozzle["logical_extruder"] == 2 and nozzle["volume_type"] == 0 for material in actual["completed"] for nozzle in material["nozzles"])
        assert host.command("config") == before
        host.command("save", path=str(out / "auto-retained-preserved.3mf"))
        record("Auto uses retained material flow variants despite an alternate configured flow; raw all-variant Auto remains unavailable", routing=actual)
        host.command("open", path=str(ROOT / "native/Studio/Tests/RoutingFixtures/invalid-purge-extent.3mf"))
        invalid_extent = host.command("config")
        assert invalid_extent["routing"]["global_requires_repair"] and invalid_extent["routing"]["issue"]
        reviewed = copy.deepcopy(composed); reviewed["filament_map_mode"] = "Manual"
        reviewed["filament_map"] = [1, 2]; reviewed["filament_volume_map"] = [0, 1]
        reviewed["nozzle_volume_types"] = [0, 1]
        reviewed["nozzle_configuration"] = [[{"volume_type": 0, "count": 1}], [{"volume_type": 1, "count": 6}]]
        host.command("profiles", selection=reviewed, preserve_routing_scope=True, apply_active_routing=True, repair_invalid_routing=True)
        assert not host.command("config")["routing"]["global_requires_repair"]
        host.command("save", path=str(out / "repaired-extent.3mf"))
        record("Core-only purge extent issue is durable and explicit reviewed setup repairs it transactionally")
        report["success"] = True
    except Exception as error:
        report["error"] = str(error); raise
    finally:
        report["elapsed_seconds"] = time.monotonic() - start; report["host_exit_code"] = host.close()
        (out / "mode-tests.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({"success": True, "cases": len(report["cases"]), "receipt": str(out / "mode-tests.json")}))

if __name__ == "__main__": main()
