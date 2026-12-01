#!/usr/bin/env python3
"""Stage pinned public resources only. No user presets, credentials, or account data."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess

from native_inputs import REPO as NATIVE, UPSTREAM_COMMIT, sha256, upstream_source, verify_upstream

PINNED_RESOURCES = {
    "cert/printer.cer": "36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0",
    # The LAN-only app bundles the pinned H2C (31B) English HMS tables.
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
    inputs = [Path("profiles/BBL.json")]
    inputs += [path for path in resources if path.is_relative_to("profiles/BBL")]
    inputs += [path for path in resources if path.is_relative_to("info")]
    inputs += [path for path in resources if path.parent == Path("printers") and path.match("*.json")]
    # The core generates the volumetric-speed wall. Stage the other calibration meshes.
    inputs += [path for path in resources if path.is_relative_to("calib") and path.suffix.lower() in {".stl", ".3mf"}]
    inputs += [path for path in resources if path.parent == Path("flush") and path.match("flush_data_*")]
    inputs += [Path(path) for path in PINNED_RESOURCES]
    return inputs


def stage_source_resources(source, bundle, revision):
    git, tree = committed_inputs(source, revision)
    relative_inputs = selected_resources(tree)
    destination = bundle / "CoreResources"
    expected = set(relative_inputs) | {Path("manifest.json")}
    if destination.is_symlink() or (bundle / "BambuStudio-LICENSE.txt").is_symlink():
        raise RuntimeError("Build output must not redirect the vendor resources")
    for path in destination.rglob("*"):
        if path.is_symlink() or (not path.is_dir() and path.relative_to(destination) not in expected):
            raise RuntimeError("Unexpected existing vendor resource. Use a fresh app build directory.")
    inputs = [(Path("resources") / path, destination / path, path.as_posix()) for path in relative_inputs]
    inputs.append((Path("LICENSE"), bundle / "BambuStudio-LICENSE.txt", None))
    for path, _, _ in inputs:
        if path not in tree or tree[path][0] not in {b"100644", b"100755"}:
            raise RuntimeError("Expected regular file from pinned Bambu Studio source: " + str(path))

    copied = {}
    # Read the committed blobs directly, including with a checkout that has local extra files.
    with subprocess.Popen([*git, "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as blobs:
        try:
            for path, output, relative in inputs:
                mode, oid = tree[path]
                blobs.stdin.write(oid + b"\n")
                blobs.stdin.flush()
                header = blobs.stdout.readline().split()
                if len(header) != 3 or header[:2] != [oid, b"blob"]:
                    raise RuntimeError("Cannot read pinned upstream resource: " + str(path))
                size = int(header[2])
                data = blobs.stdout.read(size)
                if len(data) != size or blobs.stdout.read(1) != b"\n":
                    raise RuntimeError("Incomplete pinned upstream resource: " + str(path))
                digest = hashlib.sha256(data).hexdigest()
                if relative in PINNED_RESOURCES and PINNED_RESOURCES[relative] != digest:
                    raise RuntimeError("Unexpected pinned vendor resource hash: " + relative)
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_bytes(data)
                output.chmod(0o755 if mode == b"100755" else 0o644)
                if sha256(output) != digest:
                    raise RuntimeError("Resource copy hash mismatch: " + str(path))
                if relative is not None:
                    copied[relative] = digest
        except BaseException:
            blobs.kill()
            raise
        finally:
            blobs.stdin.close()
        if blobs.wait():
            raise RuntimeError("Pinned Git blob reader did not complete")
    manifest = {"source_commit": revision, "files": copied}
    (destination / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return len(copied)


def main():
    source = upstream_source()
    verify_upstream(source)
    bundle = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["UNLOCALIZED_RESOURCES_FOLDER_PATH"]
    count = stage_source_resources(source, bundle, UPSTREAM_COMMIT)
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
