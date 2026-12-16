#!/usr/bin/env python3
"""Stage pinned public resources only. No user presets, credentials, or account data."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess

from native_inputs import (
    P3C_PROFILES_COMMIT, REPO as NATIVE, UPSTREAM_COMMIT, p3c_profile_source, sha256,
    upstream_source, verify_p3c_profile_source, verify_upstream,
)

VENDOR_PROFILE = Path("profiles/BBL.json")
PROFILE_ROOT = Path("resources/profiles/BBL")
P3C_MODEL = "Bambu Lab P3C"
P3C_NOZZLES = ("0.2", "0.4", "0.6", "0.8")
P3C_TEMPLATES = ("change_filament_gcode", "layer_change_gcode", "machine_end_gcode",
                 "machine_start_gcode", "time_lapse_gcode")
P3C_SHARED_TEMPLATE = "fdm_filament_template_p3c"
P3C_ROW_COUNTS = {"machine_model": 1, "machine": 9, "process": 16, "filament": 141}
P3C_FILAMENT_FILENAMES = {
    "Bambu Support For PA/PET @BBL P3C": "Bambu Support For PA PET @BBL P3C",
    "Bambu Support For PLA/PETG @BBL P3C": "Bambu Support For PLA-PETG @BBL P3C",
    "Bambu Support For PLA/PETG @BBL P3C 0.2 nozzle": "Bambu Support For PLA-PETG @BBL P3C 0.2 nozzle",
}

PINNED_RESOURCES = {
    "cert/printer.cer": "36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0",
    # Text only for these model-specific tables. Only H2C has qualified actions.
    "hms/hms_en_20P.json": "e4f067d027b9bcbb9bbf6cb90f41f11130cf4d83dffd3dee101db7826dc808c3",
    "hms/hms_en_22E.json": "87426021aea2bd4e8d721e46e1c86808fd7c6fc06f52baf6d952ead9e8d14d1e",
    "hms/hms_en_26A.json": "2c586ce50b03d04903b2fa43e013fde385c0a98bd0653f5c925011ebdbb4ece8",
    "hms/hms_en_32X.json": "433e3d1e8b77ff40546a09fab17ee16b49bf2aa8f5b2bdb3076fc1281d7fbfcb",
    "hms/hms_en_094.json": "047c15e2140738ec08258b74536e6cb996cddf0c586c5c39e2318e54125a9e76",
    "hms/hms_en_093.json": "7801fd6c355854b62ecb62ee32727b4e5dcca908841dbcfd5e5de45b3dfd1c25",
    "hms/hms_en_239.json": "c1d23d5302756d57df5cb9bc795d95fc54ef1db7565dca1f04b69a024886426a",
    "hms/hms_en_31B.json": "dcf63657bff5451f0715ea3c032efe482279bc8cbc28cb9b8ae51c7354826574",
    "hms/hms_action_31B.json": "398b35c2349e009ec8e9e291cc96b99bc5bd413e27303f1c90ae7d0ac52b1573",
}


def committed_inputs(source, revision):
    git = ["git", "--no-replace-objects", "-C", str(source)]
    records = subprocess.check_output([*git, "ls-tree", "-rz", "--full-tree", revision, "--", "resources", "LICENSE"])
    tree = {}
    for entry in records.split(b"\0"):
        if entry:
            metadata, name = entry.split(b"\t", 1)
            mode, _, oid = metadata.split()
            tree[Path(os.fsdecode(name))] = (mode, oid)
    return git, tree


def selected_resources(tree):
    resources = sorted(path.relative_to("resources") for path in tree if path.is_relative_to("resources"))
    inputs = [VENDOR_PROFILE]
    inputs += [path for path in resources if path.is_relative_to("profiles/BBL")]
    inputs += [path for path in resources if path.is_relative_to("info")]
    inputs += [path for path in resources if path.parent == Path("printers") and path.match("*.json")]
    # The core generates the volumetric-speed wall. Stage the other calibration meshes.
    inputs += [path for path in resources if path.is_relative_to("calib") and path.suffix.lower() in {".stl", ".3mf"}]
    inputs += [path for path in resources if path.parent == Path("flush") and path.match("flush_data_*")]
    inputs += [Path(path) for path in PINNED_RESOURCES]
    return inputs


def regular_blob(tree, path):
    if path not in tree or tree[path][0] not in {b"100644", b"100755"}:
        raise RuntimeError("Expected regular file from pinned Bambu Studio source: " + str(path))
    return tree[path]


@contextmanager
def committed_reader(git, tree):
    # Read the committed blobs directly, including with a checkout that has local extra files.
    # A partial checkout must have every staged blob before Xcode starts.
    offline = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    with subprocess.Popen([*git, "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          env=offline) as blobs:
        def read(path):
            mode, oid = regular_blob(tree, path)
            blobs.stdin.write(oid + b"\n")
            blobs.stdin.flush()
            header = blobs.stdout.readline().split()
            if len(header) != 3 or header[:2] != [oid, b"blob"]:
                raise RuntimeError("Missing local pinned upstream resource. Run scripts/native-build.py fetch: " + str(path))
            size = int(header[2])
            data = blobs.stdout.read(size)
            if len(data) != size or blobs.stdout.read(1) != b"\n":
                raise RuntimeError("Incomplete pinned upstream resource: " + str(path))
            return mode, data

        try:
            yield read
        except BaseException:
            blobs.kill()
            raise
        finally:
            blobs.stdin.close()
        if blobs.wait():
            raise RuntimeError("Pinned Git blob reader did not complete")


def committed_files(git, tree, paths):
    for path in paths:
        regular_blob(tree, path)
    with committed_reader(git, tree) as read:
        for path in paths:
            yield path, read(path)


def profile_blob_path(domain, row):
    relative = Path(row["sub_path"])
    folder = "machine" if domain == "machine_model" else domain
    if relative.parent != Path(folder) or relative.suffix != ".json" or "\\" in row["sub_path"]:
        raise RuntimeError("Unexpected P3C profile path: " + row["sub_path"])
    return PROFILE_ROOT / relative


def p3c_inheritance(domain, base_rows, official_rows, names, read_base, read_official):
    """Retain Bambu's native inheritance graph for P3C without replacing shared base profiles."""
    base = {row["name"]: row for row in base_rows}
    official = {row["name"]: row for row in official_rows}
    bound = {}
    visiting = set()
    transformed = {}

    def bind(name):
        if name in bound:
            return bound[name]
        if name in visiting or name not in official:
            raise RuntimeError("Invalid P3C profile name or inheritance: " + name)
        visiting.add(name)
        entry = official[name]
        source_path = profile_blob_path(domain, entry)
        mode, raw = read_official(source_path)
        data = json.loads(raw)
        if data.get("name") != name:
            raise RuntimeError("Invalid P3C profile name or inheritance: " + name)
        official_data = data.copy()
        if data.get("inherits"):
            data["inherits"] = bind(data["inherits"])
        if data.get("include"):
            data["include"] = [bind(parent) for parent in data["include"]]
        mapped = name
        if name not in names:
            same = name in base and data == json.loads(read_base(profile_blob_path(domain, base[name]))[1])
            if not same:
                key = hashlib.sha256((domain + "\0" + name).encode()).hexdigest()[:16]
                mapped = "Polyform P3C inherited " + key
                if mapped in base or mapped in official:
                    raise RuntimeError("P3C inheritance name collides with a vendor profile")
                entry = {"name": mapped, "sub_path": f"{domain}/{mapped}.json"}
                data["name"] = mapped
                data["instantiation"] = "false"
        if data != official_data:
            output = profile_blob_path(domain, entry)
            transformed[name] = (entry, output, (mode, (json.dumps(data, indent=4) + "\n").encode()), {
                "upstream_path": source_path.relative_to("resources").as_posix(),
                "upstream_sha256": hashlib.sha256(raw).hexdigest(),
            })
        visiting.remove(name)
        bound[name] = mapped
        return mapped

    for row in official_rows:
        if row["name"] in names:
            bind(row["name"])

    entries = []
    replacements = {}
    provenance = {}
    for row in official_rows:
        name = row["name"]
        if name in transformed:
            entry, path, data, origin = transformed[name]
            entries.append(entry)
            if path in replacements:
                raise RuntimeError("P3C inheritance resources collide")
            replacements[path] = data
            provenance[path.relative_to("resources").as_posix()] = origin
        elif name in names:
            entries.append(row)
    return entries, replacements, provenance


# Only copy the reviewed process and material fields from the second pin.
# All machine definitions, project overrides and installed user profiles stay
# on their original path. In particular this does not opt into other tool modes.
PROFILE_FIXES = {
    "filament": frozenset("""
        nozzle_temperature nozzle_temperature_initial_layer filament_max_volumetric_speed
        filament_flow_ratio additional_cooling_fan_speed optional_cooling_fan_speed
        fan_cooling_layer_time filament_dev_drying_cooling_temperature
        effect_plate_temp effect_plate_temp_initial_layer eng_plate_temp eng_plate_temp_initial_layer
        filament_retraction_speed filament_deretraction_speed filament_retraction_length
    """.split()),
    "process": frozenset({"initial_layer_infill_line_width", "seam_embedded_headroom"}),
}


def updated_stock_profiles(base_git, base_tree, git, tree):
    root = Path("resources/profiles/BBL")
    updated, fields = {}, {}
    with committed_reader(base_git, base_tree) as old, committed_reader(git, tree) as new:
        for path in sorted(base_tree.keys() & tree.keys()):
            domain = path.parent.name
            if (domain not in PROFILE_FIXES or path.parent != root / domain
                    or path.suffix != ".json" or tree[path] == base_tree[path]):
                continue
            mode, original = old(path)
            base = json.loads(original)
            upstream = json.loads(new(path)[1])
            if base.get("name") != upstream.get("name") or base.get("inherits") != upstream.get("inherits"):
                continue
            keys = sorted(k for k in PROFILE_FIXES[domain] if k in upstream and base.get(k) != upstream[k])
            if not keys:
                continue
            for k in keys:
                if k in base:
                    a, b = base[k], upstream[k]
                    if type(a) is not type(b) or (isinstance(a, list) and len(a) != len(b)):
                        raise RuntimeError(f"Incompatible profile values in {path}, field {k}")
                base[k] = upstream[k]
            relative = path.relative_to("resources")
            updated[relative] = mode, (json.dumps(base, indent=4) + "\n").encode()
            fields[relative.as_posix()] = keys
    return updated, fields


def p3c_overlay(base_git, base_tree, source):
    git, tree = committed_inputs(source, P3C_PROFILES_COMMIT)
    notice = Path("LICENSE")
    if notice not in tree or tree[notice] != base_tree.get(notice):
        raise RuntimeError("P3C profiles require a different upstream license")
    vendor = Path("resources") / VENDOR_PROFILE
    base_bytes = dict(committed_files(base_git, base_tree, [vendor]))[vendor][1]
    source_bytes = dict(committed_files(git, tree, [vendor]))[vendor][1]
    merged, upstream = json.loads(base_bytes), json.loads(source_bytes)
    machines = {f"{P3C_MODEL} {diameter} nozzle" for diameter in P3C_NOZZLES}
    templates = {f"{P3C_MODEL} 0.4 nozzle template {template}" for template in P3C_TEMPLATES}
    extra_paths = [Path("resources/profiles/BBL/Bambu Lab P3C_cover.png"), Path("resources/printers/N11.json")]
    rows_by_path = {}
    names_by_domain = {}
    p3c_preset = re.compile(r".+ @BBL P3C(?: 0\.[2468] nozzle)?")
    for domain, count in P3C_ROW_COUNTS.items():
        key = domain + "_list"
        base_names = {row["name"] for row in merged[key]}
        if domain in ("machine_model", "machine"):
            names = {P3C_MODEL} if domain == "machine_model" else machines | templates
            rows = [row for row in upstream[key] if row["name"] in names]
        else:
            rows = [row for row in upstream[key] if p3c_preset.fullmatch(row["name"]) or
                    (domain == "filament" and row["name"] == P3C_SHARED_TEMPLATE)]
        names = {row["name"] for row in rows}
        if len(rows) != count or len(names) != count or names & base_names:
            raise RuntimeError("Unexpected P3C profile inventory for " + domain)
        folder = "machine" if domain == "machine_model" else domain
        for row in rows:
            name, sub_path = row["name"], row["sub_path"]
            filename = P3C_FILAMENT_FILENAMES.get(name, name) if domain == "filament" else name
            if Path(filename).name != filename or "\\" in filename or sub_path != f"{folder}/{filename}.json":
                raise RuntimeError("Unexpected P3C profile path: " + sub_path)
            path = profile_blob_path(domain, row)
            if path in rows_by_path:
                raise RuntimeError("P3C profile resources collide")
            rows_by_path[path] = (domain, name)
        names_by_domain[domain] = names
    paths = [*rows_by_path, *extra_paths]
    if len(set(paths)) != len(paths) or any(path in base_tree for path in paths):
        raise RuntimeError("P3C profiles must only add resources to the engine bundle")
    added = dict(committed_files(git, tree, paths))
    for path, (domain, name) in rows_by_path.items():
        row = json.loads(added[path][1])
        if domain == "machine_model" and row.get("model_id") != "N11":
            raise RuntimeError("Unexpected P3C vendor model ID")
        if name in machines and (row.get("printer_model") != P3C_MODEL or row.get("instantiation") != "true"):
            raise RuntimeError("Unexpected P3C machine profile: " + name)
    n11 = json.loads(added[extra_paths[1]][1])["00.00.00.00"]
    if n11.get("display_name") != P3C_MODEL or n11.get("model_id") != "N11":
        raise RuntimeError("Unexpected P3C device description")
    provenance = {}
    with committed_reader(base_git, base_tree) as read_base, committed_reader(git, tree) as read_official:
        for domain, names in names_by_domain.items():
            key = domain + "_list"
            rows, transformed, origins = p3c_inheritance(domain, merged[key], upstream[key], names,
                                                         read_base, read_official)
            if any(path in base_tree for path in transformed):
                raise RuntimeError("P3C inheritance must preserve existing profile resources")
            merged[key].extend(rows)
            added.update(transformed)
            provenance.update(origins)
    changes = {path.relative_to("resources"): value for path, value in added.items()}
    metadata = {
        "source_commit": P3C_PROFILES_COMMIT,
        "base_vendor_manifest_sha256": hashlib.sha256(base_bytes).hexdigest(),
        "upstream_vendor_manifest_sha256": hashlib.sha256(source_bytes).hexdigest(),
        "added_files": sorted(path.as_posix() for path in changes),
        "transformed_profiles": provenance,
    }
    stock, fields = updated_stock_profiles(base_git, base_tree, git, tree)
    if stock.keys() & changes.keys():
        raise RuntimeError("Profile fixes must preserve the P3C overlay")
    if fields:
        changes.update(stock)
        metadata["stock_profile_fields"] = fields
    changes[VENDOR_PROFILE] = (base_tree[vendor][0], (json.dumps(merged, indent=4) + "\n").encode())
    return changes, metadata


def stage_source_resources(source, bundle, revision, *, p3c_source=None):
    git, tree = committed_inputs(source, revision)
    relative_inputs = selected_resources(tree)
    changes, metadata = p3c_overlay(git, tree, p3c_source) if p3c_source is not None else ({}, None)
    destination = bundle / "CoreResources"
    expected = set(relative_inputs) | changes.keys() | {Path("manifest.json")}
    if destination.is_symlink() or (bundle / "BambuStudio-LICENSE.txt").is_symlink():
        raise RuntimeError("Build output must not redirect the vendor resources")
    for path in destination.rglob("*"):
        if path.is_symlink() or (not path.is_dir() and path.relative_to(destination) not in expected):
            raise RuntimeError("Unexpected existing vendor resource. Use a fresh app build directory.")
    copied = {}

    def copy_resource(output, relative, mode, data):
        digest = hashlib.sha256(data).hexdigest()
        if relative in PINNED_RESOURCES and PINNED_RESOURCES[relative] != digest:
            raise RuntimeError("Unexpected pinned vendor resource hash: " + relative)
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_bytes(data)
        output.chmod(0o755 if mode == b"100755" else 0o644)
        if sha256(output) != digest:
            raise RuntimeError("Resource copy hash mismatch: " + str(output))
        if relative is not None:
            copied[relative] = digest

    inputs = [Path("resources") / path for path in relative_inputs if path not in changes] + [Path("LICENSE")]
    for path, (mode, data) in committed_files(git, tree, inputs):
        if path == Path("LICENSE"):
            copy_resource(bundle / "BambuStudio-LICENSE.txt", None, mode, data)
        else:
            relative = path.relative_to("resources")
            copy_resource(destination / relative, relative.as_posix(), mode, data)
    for path, (mode, data) in changes.items():
        copy_resource(destination / path, path.as_posix(), mode, data)
    manifest = {"source_commit": revision, "files": copied}
    if metadata is not None:
        manifest["profile_overlay"] = metadata
    (destination / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return len(copied)


def verify_staged_profile_overlay(source, bundle, revision, profiles):
    git, tree = committed_inputs(source, revision)
    changes, provenance = p3c_overlay(git, tree, profiles)
    resources = bundle / "CoreResources"
    manifest_path = resources / "manifest.json"
    if resources.is_symlink() or manifest_path.is_symlink():
        raise RuntimeError("The staged P3C resources must stay inside the app bundle")
    manifest = json.loads(manifest_path.read_bytes())
    if manifest.get("source_commit") != revision or manifest.get("profile_overlay") != provenance:
        raise RuntimeError("Staged P3C profile provenance differs from the pinned inputs")
    for path, (_, data) in changes.items():
        expected = hashlib.sha256(data).hexdigest()
        output = resources / path
        if (manifest["files"].get(path.as_posix()) != expected or not output.is_file()
                or output.resolve() != resources.resolve() / path or sha256(output) != expected):
            raise RuntimeError("Staged P3C resource differs from the pinned inputs: " + path.as_posix())
    return len(changes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-app", type=Path, help="Verify the staged P3C overlay in a built app")
    options = parser.parse_args()
    source = upstream_source()
    verify_upstream(source)
    profiles = p3c_profile_source()
    verify_p3c_profile_source(profiles)
    if options.check_app is not None:
        count = verify_staged_profile_overlay(source, options.check_app.resolve(), UPSTREAM_COMMIT, profiles)
        print(f"Verified {count} staged printer resources against the pinned local sources")
        return
    bundle = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["UNLOCALIZED_RESOURCES_FOLDER_PATH"]
    count = stage_source_resources(source, bundle, UPSTREAM_COMMIT, p3c_source=profiles)
    layout = NATIVE / "Studio/Resources/DesktopSettingsLayout.json"
    layout_data = json.loads(layout.read_text())
    if layout_data["source_commit"] != UPSTREAM_COMMIT:
        raise RuntimeError("Desktop settings layout targets a different upstream revision")
    schema = NATIVE / "core/generated/settings-schema.json"
    if sha256(schema) != layout_data["settings_schema_sha256"]:
        raise RuntimeError("Desktop settings layout schema changed; regenerate it before building")
    for relative, expected in layout_data["source_files_sha256"].items():
        candidate = source / relative
        if not candidate.is_file() or sha256(candidate) != expected:
            raise RuntimeError("Desktop settings layout source changed: " + relative)
    shutil.copy2(layout, bundle / layout.name)
    # Bambu Studio's setting explanations, per-choice tips and Wiki links
    # (scripts/generate-setting-help.py), staged only while they match the pinned source.
    setting_help = NATIVE / "Studio/Resources/SettingHelp.json"
    for relative, expected in json.loads(setting_help.read_text())["source_files_sha256"].items():
        candidate = source / relative
        if not candidate.is_file() or hashlib.sha256(candidate.read_bytes()).hexdigest() != expected:
            raise RuntimeError("Setting help source changed: " + relative)
    shutil.copy2(setting_help, bundle / setting_help.name)
    fixtures = bundle / "Fixtures"
    fixtures.mkdir(exist_ok=True)
    fixture = NATIVE / "fixtures/painted-two-material-bridge.3mf"
    if hashlib.sha256(fixture.read_bytes()).hexdigest() != "10bfc07c547480873982cd75272572f7d7b12cc90859a5dd1d0b85cf94064067":
        raise RuntimeError("Native project fixture differs from qualified desktop input")
    shutil.copy2(fixture, fixtures / fixture.name)
    generic = NATIVE / "fixtures/generic-components.3mf"
    if hashlib.sha256(generic.read_bytes()).hexdigest() != "f275289e80209b89e99be8acf1471a1d92cc37ea4a135d9a8be36474f373c7af":
        raise RuntimeError("Generic assembly fixture differs from qualified import input")
    shutil.copy2(generic, fixtures / generic.name)
    print(f"Staged {count} verified public resource files")


if __name__ == "__main__":
    main()
