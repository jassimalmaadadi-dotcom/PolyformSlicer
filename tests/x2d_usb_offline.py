#!/usr/bin/env python3
"""Probe StudioHost's real editable-project, slice and USB package paths without a printer."""
import argparse
from contextlib import contextmanager
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile

X2D = "Bambu Lab X2D 0.4 nozzle"
H2C = "Bambu Lab H2C 0.4 nozzle"
NONE = "1#0|4#0"
FOUR = "1#0|4#1"
SETTINGS = "Metadata/project_settings.config"


@contextmanager
def session(host, resources, root):
    # Each call starts a fresh engine with no shared workspace or pairing data.
    with tempfile.TemporaryDirectory(dir=root) as directory:
        with subprocess.Popen([host, resources, Path(directory) / "workspace"], cwd=directory,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True) as proc:
            def command(name, expect_error=None, **params):
                proc.stdin.write(json.dumps(dict(command=name, mesh=False, **params)) + "\n")
                proc.stdin.flush()
                for line in proc.stdout:
                    try:
                        reply = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(reply, dict) or "success" not in reply:
                        continue
                    if expect_error:
                        assert not reply["success"] and expect_error in reply["error"], (name, reply.get("error"))
                        return reply["error"]
                    assert reply["success"], (name, reply["error"])
                    return reply
                raise RuntimeError(f"StudioHost exited while handling {name}")

            try:
                yield command
            finally:
                proc.stdin.close()
                proc.wait(timeout=10)


def profile(model="X2D", side=1):
    return dict(printer=f"Bambu Lab {model} 0.4 nozzle", process=f"0.20mm Standard @BBL {model}",
                filaments=[f"Generic PLA @BBL {model} 0.4 nozzle"], filament_map=[side],
                filament_volume_map=[0], filament_map_mode="Manual",
                overrides={"curr_bed_type": "Textured PEI Plate"})


def revised(command, name, **params):
    return command(name, expected_revision=command("snapshot")["document"]["revision"], **params)


def declare(command, side):
    revised(command, "routing", selection=profile(side=side),
            x2d_usb_ams={"single_slot": [0, 0], "four_slot": [int(side == 1), int(side == 2)]})


def rewrite(source, dest, **changes):
    with zipfile.ZipFile(source) as original, zipfile.ZipFile(dest, "w") as edited:
        for entry in original.infolist():
            data = original.read(entry)
            if entry.filename == SETTINGS:
                settings = json.loads(data)
                settings.update(changes)
                data = json.dumps(settings).encode()
            edited.writestr(entry, data)


def package(command, dest, routes, counts=(NONE, NONE)):
    result = revised(command, "slice_package", workers=1, output_directory=str(dest))
    receipt = result["package_receipt"]
    assert receipt["structurally_verified"] and not receipt["physical_print_qualified"]
    path = Path(result["package_path"])
    assert hashlib.sha256(path.read_bytes()).hexdigest() == receipt["archive_sha256"]
    observed = result["report"]["routing"]
    assert observed["checked_extrusion_moves"] > 0
    assert {row["material"]: [n["logical_extruder"] for n in row["nozzles"]]
            for row in observed["completed"]} == {i + 1: [side] for i, side in enumerate(routes)}
    with zipfile.ZipFile(path) as z:
        assert z.testzip() is None
        gcode = z.read("Metadata/plate_1.gcode")
        assert hashlib.sha256(gcode).hexdigest() == receipt["gcode_sha256"]
        assert hashlib.md5(gcode).hexdigest() == z.read("Metadata/plate_1.gcode.md5").decode().strip().lower()
        settings = json.loads(z.read(SETTINGS))
        assert settings["print_compatible_printers"] == [X2D]
        assert settings["extruder_ams_count"] == list(counts)
        lines = gcode.decode().splitlines()
        assert f'; print_compatible_printers = "{X2D}"' in lines
        assert "; extruder_ams_count = " + ";".join(counts) in lines
        model = ET.fromstring(z.read("Metadata/model_settings.config"))
        metadata = {m.get("key"): m.get("value") for m in model.iter("metadata")}
        for key, stem in [("thumbnail_file", "plate_1"), ("thumbnail_no_light_file", "plate_no_light_1"),
                          ("top_file", "top_1"), ("pick_file", "pick_1"), (None, "plate_1_small")]:
            member = f"Metadata/{stem}.png"
            if key:
                assert metadata[key] == member
            data = z.read(member)
            size = 512 if key else 128
            assert data[:8] == b"\x89PNG\r\n\x1a\n" and struct.unpack(">II", data[16:24]) == (size, size)
        commands = [line.split(";", 1)[0].strip() for line in lines]
        normalized = "\n".join(filter(None, commands)).encode()
        return hashlib.sha256(normalized).hexdigest()


def rejected(command, path, reason):
    revision = command("snapshot")["document"]["revision"]
    message = revised(command, "slice_package", workers=1, output_directory=str(path), expect_error=reason)
    assert not path.exists() and command("snapshot")["document"]["revision"] == revision
    return message


def mixed_h2c_cube(command, components="3,2"):
    selection = profile("H2C")
    colors = ["#FFFFFF", "#FF3B5C", "#153DFF", "#191919"]
    blend = command("blend_colors", colors=[colors[2], colors[1]], weights=[45, 55])["color"]
    selection.update(filaments=selection["filaments"] * 2 + ["Bambu PLA Basic @BBL H2C",
                     "Generic PA-CF @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"],
                     filament_map_mode="Auto For Flush", filament_map=[2, 2, 2, 1, 2], filament_volume_map=[0] * 5)
    selection["overrides"].update(filament_colour=";".join(colors + [blend]), filament_is_mixed="0,0,0,0,1",
                                  filament_mixed_components=f'"";"";"";"";"{components}"',
                                  filament_mixed_sublayer_ratios='"";"";"";"";"0.4500,0.5500"')
    command("profiles", selection=selection)
    obj = command("add_primitive", kind="cube", size_mm=8)["added"]["object_id"]
    return obj, colors + [blend]


def mixed_h2c(command, dest, *, layer_change=False):
    obj, colors = mixed_h2c_cube(command)
    assert command("snapshot")["document"]["prepare_prime_towers"][0]["state"] == "single_filament"
    if layer_change:
        command("object_filament", object_id=obj, filament=2)
        command("custom_gcode_set", type="filament_change", z=4.0, filament=5)
    else:
        command("object_filament", object_id=obj, filament=5)
    document = command("snapshot")["document"]
    preview = document["prepare_prime_towers"][0]
    assert preview["visible"] and preview["filaments"] == [2, 3] and preview["position_mm"][:2] == [165, 250]

    # Slice a fresh plate without arranging first or supplying tower coordinates.
    authored = command("config")["config"]
    result = command("slice_package", expected_revision=document["revision"], workers=1, output_directory=str(dest))
    assert command("snapshot")["document"]["revision"] == document["revision"]
    assert command("config")["config"] == authored
    tower = result["report"]["prime_tower"]
    assert tower["default_placement"] and [tower["x"], tower["y"]] == preview["position_mm"][:2]
    assert tower["estimated_size"] == preview["size_mm"][:2] and result["report"]["gcode_check"]["error_code"] == 0
    routing = result["report"]["routing"]
    assert routing["checked_extrusion_moves"] > 0
    groups = {row["material"]: {n["nozzle_group"] for n in row["nozzles"]} for row in routing["completed"]}
    assert set(groups) == {2, 3}
    receipt = result["package_receipt"]
    assert receipt["structurally_verified"] and not receipt["physical_print_qualified"]
    with zipfile.ZipFile(result["package_path"]) as z:
        assert z.testzip() is None
        assert z.read("Metadata/plate_1.gcode") == Path(result["gcode_path"]).read_bytes()
        assert z.read("Metadata/plate_1.png").startswith(b"\x89PNG\r\n\x1a\n")
        settings = json.loads(z.read(SETTINGS))
        assert settings["filament_colour"] == colors
        assert settings["filament_is_mixed"] == ["0", "0", "0", "0", "1"]
        assert settings["filament_mixed_components"][4] == "3,2"
        assert settings["filament_mixed_sublayer_ratios"][4] == "0.4500,0.5500"
        info = ET.fromstring(z.read("Metadata/slice_info.config"))
        mixed, = info.iter("mixed_filament")
        assert (mixed.get("id"), mixed.get("components"), mixed.get("color")) == ("5", "3,2", colors[4])
        physical = {int(f.get("id")): f for f in info.iter("filament")}
        assert set(physical) == {2, 3}
        for slot, f in physical.items():
            directly_used = "true" if layer_change and slot == 2 else "false"
            assert float(f.get("used_g")) > 0 and f.get("directly_used") == directly_used
            assert {int(i) for i in f.get("group_id").split(",")} == groups[slot]

    arranged, = command("arrange", scope="plate")["arrange"]["prime_towers"]
    # Arrange converts through the engine's scaled integer coordinates.
    assert all(abs(arranged[axis] - tower[axis]) < 0.00002 for axis in ("x", "y"))
    if layer_change:
        return
    second = command("add_primitive", kind="cube", size_mm=8)["added"]["object_id"]
    command("object_filament", object_id=second, filament=2)
    combined = command("snapshot")["document"]["prepare_prime_towers"][0]
    assert combined["filaments"] == [2, 3] and combined["size_mm"][:2] == preview["size_mm"][:2]
    command("prime_tower_transform", plate=0, position_mm=[150, 245], rotation_degrees=0)
    saved = command("snapshot")["document"]["prepare_prime_towers"][0]
    assert not saved["default_placement"] and saved["position_mm"][:2] == [150, 245]


def mixed_h2c_modifier(command, dest):
    obj, _ = mixed_h2c_cube(command)
    command("object_filament", object_id=obj, filament=2)
    modifier = command("add_volume", object_id=obj, type="modifier", shape="cube",
                       size_mm=5, placement="center")["added"]["volume_id"]
    command("volume_filament", object_id=obj, volume_ids=[modifier], filament=5)
    document = command("snapshot")["document"]
    preview = document["prepare_prime_towers"][0]
    assert preview["visible"] and preview["filaments"] == [2, 3] and preview["position_mm"][:2] == [165, 250]

    # A material-changing modifier still needs a tower even though its
    # thumbnail can only be handled through the explicit preview-only path.
    result = command("slice_package", expected_revision=document["revision"], workers=1, output_directory=str(dest),
                     allow_preview_only_on_package_failure=True)
    report = result["report"]
    assert report["preview_only"] and "material-changing modifier thumbnails" in report["package_error"]
    assert "package_path" not in result and "package_receipt" not in result
    assert report["gcode_check"]["error_code"] == 0 and report["routing"]["checked_extrusion_moves"] > 0
    assert {row["material"] for row in report["routing"]["completed"]} == {2, 3}
    tower = report["prime_tower"]
    assert tower["default_placement"] and [tower["x"], tower["y"]] == preview["position_mm"][:2]
    assert tower["estimated_size"] == preview["size_mm"][:2]
    assert command("snapshot")["document"]["revision"] == document["revision"]
    arranged, = command("arrange", scope="plate")["arrange"]["prime_towers"]
    assert all(abs(arranged[axis] - tower[axis]) < 0.00002 for axis in ("x", "y"))


def run(host, resources, root):
    def launch():
        return session(host, resources, root)

    with launch() as cmd:
        mixed_h2c(cmd, root / "mixed-h2c")
    with launch() as cmd:
        mixed_h2c(cmd, root / "mixed-h2c-layer", layer_change=True)
    print("H2C assigned and layer-change mixes, tower, routing, thumbnails and physical filament usage passed")

    with launch() as cmd:
        mixed_h2c_modifier(cmd, root / "mixed-h2c-modifier")
    print("H2C mixed modifier reserves the same tower in Prepare, Slice and Arrange with preview-only output")

    for components in ("3,4294967298", "3,2junk"):
        with launch() as cmd:
            obj, _ = mixed_h2c_cube(cmd, components)
            cmd("object_filament", object_id=obj, filament=5)
            document = cmd("snapshot")["document"]
            preview = document["prepare_prime_towers"][0]
            assert not preview["visible"] and preview["state"] == "mixed_filament_unavailable", (components, preview)
            cmd("arrange", scope="plate", expect_error="Invalid mixed filament for prime tower")
            assert cmd("snapshot")["document"]["revision"] == document["revision"]
    print("Malformed H2C mix component IDs rejected in Prepare and Arrange")

    clean = root / "0.3mf"
    digests = []
    for side, counts in enumerate([(NONE, NONE), (FOUR, NONE), (NONE, FOUR)]):
        saved = root / f"{side}.3mf"
        with launch() as cmd:
            cmd("profiles", selection=profile("H2C"))
            cmd("add_primitive", kind="cube", size_mm=8)
            revised(cmd, "profiles", selection=profile(side=side or 1),
                    preserve_routing_scope=True, apply_active_routing=True)
            if side:
                declare(cmd, side)
            cmd("save", path=str(saved))
            digests.append(package(cmd, root / f"fresh-{side}", [side or 1], counts))
        with launch() as cmd:
            cmd("open", path=str(saved))
            assert package(cmd, root / f"cold-{side}", [side or 1], counts) == digests[-1]
    assert digests[0] == digests[1] and digests[2] != digests[0]
    print("Fresh and cold X2D, left and right hotends, preview references and command parity passed")

    legacy = root / "legacy.3mf"
    rewrite(clean, legacy, print_compatible_printers=[H2C])
    original = hashlib.sha256(legacy.read_bytes()).digest()
    with launch() as cmd:
        cmd("open", path=str(legacy))
        assert X2D in cmd("config")["config"]["print_compatible_printers"]
        assert package(cmd, root / "corrected", [1]) == digests[0]
        revised(cmd, "profiles", selection=profile(), preserve_routing_scope=True, apply_active_routing=True)
        assert package(cmd, root / "reapplied", [1]) == digests[0]
        cmd("settings", values={"wall_loops": "4"})
        cmd("save", path=str(root / "edits.3mf"))
    assert hashlib.sha256(legacy.read_bytes()).digest() == original
    with launch() as cmd:
        cmd("open", path=str(root / "edits.3mf"))
        assert cmd("config")["config"]["wall_loops"] == "4"
        cmd("settings", values={"wall_loops": "5"})
        cmd("undo")
        assert cmd("config")["config"]["wall_loops"] == "4"
        assert X2D in cmd("config")["config"]["print_compatible_printers"]
    custom = root / "restricted.3mf"
    rewrite(clean, custom, print_compatible_printers=[H2C], different_settings_to_system=["compatible_printers", "", ""])
    with launch() as cmd:
        cmd("open", path=str(custom))
        assert H2C in cmd("config")["config"]["print_compatible_printers"]
        rejected(cmd, root / "custom", "compatible process")
    print("Legacy stock repair, custom restriction review, undo and saved edit passed")

    for index, rows in enumerate([[FOUR], ["", FOUR], ["bad", NONE], ["1#1||4#1", NONE],
                                  ["1#9|4#0", NONE], ["1#8|4#1", "1#1|4#0"], ["1#0|4#4", FOUR]]):
        bad = root / f"bad-{index}.3mf"
        rewrite(clean, bad, extruder_ams_count=rows)
        with launch() as cmd:
            cmd("open", path=str(bad))
            rejected(cmd, root / f"invalid-{index}", "AMS counts for both hotends")
            declare(cmd, 1)
            assert cmd("config")["config"]["extruder_ams_count"] == f"{FOUR};{NONE}"
            if not index:
                assert package(cmd, root / "repaired", [1], (FOUR, NONE)) == digests[0]
    for key in ("has_filament_switcher", "enable_filament_dynamic_map"):
        switched = root / f"{key}.3mf"
        rewrite(clean, switched, **{key: "1"})
        with launch() as cmd:
            cmd("open", path=str(switched))
            revised(cmd, "routing", selection=profile(), x2d_usb_ams={"single_slot": [0, 0], "four_slot": [1, 0]},
                    expect_error="connected directly")
    print("Partial, malformed and over-limit declarations, repair, switcher and dynamic exclusions passed")

    for name, other, sides, both in [("two-pla", "PLA Basic", [1, 1], True),
                                      ("pla-petg", "PETG HF", [1, 2], True),
                                      ("unused", "PLA Basic", [1, 1], False)]:
        selection = profile()
        selection.update(filaments=[f"Bambu {kind} @BBL X2D 0.4 nozzle" for kind in ("PLA Basic", other)],
                         filament_map_mode="Auto For Flush", filament_map=sides, filament_volume_map=[0, 0])
        selection["overrides"]["filament_colour"] = "#D62828;#2958B8"
        with launch() as cmd:
            cmd("profiles", selection=selection)
            cmd("add_primitive", kind="cube", size_mm=8)
            if not both:
                package(cmd, root / name, [1])
                continue
            second = cmd("add_primitive", kind="cube", size_mm=8)
            cmd("object_filament", object_id=second["added"]["object_id"], filament=2)
            cmd("arrange", scope="plate")
            message = rejected(cmd, root / f"{name}-auto", "Nozzle grouping > Custom")
            assert "Filament 1 (PLA)" in message and "left (main)" in message and "right (auxiliary)" in message
            selection["filament_map_mode"] = "Manual"
            revised(cmd, "routing", selection=selection)
            package(cmd, root / f"{name}-manual", sides)
    print("Two-material Auto refusal, reviewed Custom mappings and unused filament passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", type=Path)
    parser.add_argument("resources", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="x2d-offline-") as workspace:
        run(args.host.resolve(), args.resources.resolve(), Path(workspace))
