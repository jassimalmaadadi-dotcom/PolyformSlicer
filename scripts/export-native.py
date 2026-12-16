#!/usr/bin/env python3
"""Audit the actual Studio link and export its complete Xcode link contract."""
import argparse
import datetime
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NATIVE = Path(__file__).resolve().parents[1]  # this work copy (native, or a worktree beside it)
E0 = ROOT / "experiments/e0"
spec = importlib.util.spec_from_file_location("e0_audit", NATIVE / "core/native-build/tools/export_core.py")
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


def export(platform, build, prefix, upstream, harness, sdk_zero_provenance, dependency_build=None):
    build = build.resolve(strict=True)
    prefix, upstream, harness = (path.resolve(strict=True) for path in (prefix, upstream, harness))
    destination = NATIVE / "build" / platform
    destination.mkdir(parents=True, exist_ok=True)
    # A failed current audit must not leave a usable stale marker.
    marker = destination / "StudioLink.xcconfig"
    if marker.exists():
        history = destination / "history"
        history.mkdir(exist_ok=True)
        (history / (audit.digest(marker) + ".xcconfig")).write_bytes(marker.read_bytes())
    marker.write_text("STUDIO_CORE_LINKED = 0\n")
    contract = audit._contract(build, prefix, platform, upstream, harness)
    from native_inputs import PATCH_MANIFEST, reviewed_overlays, verify_omc
    overlays = reviewed_overlays(upstream)
    gcode_overlay = next(item for item in overlays if item["patch"].endswith("/gcode-result-move.patch"))
    baseline, targets = audit.read_probe(build)
    headers, core_evidence = audit._validate_targets(baseline, targets, build, prefix, contract["sdk"], upstream, harness, platform)
    probe, target = targets["StudioLinkProbe"], targets["StudioCore"]
    if probe["type"] != "EXECUTABLE" or target["type"] != "STATIC_LIBRARY":
        raise ValueError("Missing real Studio executable/static targets")
    probe["_e0_codemodel_paths"] = baseline["_e0_codemodel_paths"]
    expected_sources = {NATIVE / "core" / name for name in (
        "ProfileCatalog.cpp", "DocumentSession.cpp", "Engine.cpp",
        "PrintPackage.cpp", "PackageVerifier.cpp", "ThumbnailRenderer.cpp",
        "ThumbnailRendererFull.cpp", "ThumbnailRendererSparse.cpp")}
    actual_sources = {Path(s["path"]).resolve() for s in target["sources"] if not s.get("isGenerated")}
    if actual_sources != expected_sources:
        raise ValueError("Native source list differs from reviewed adapter contract")
    sdk, deployment, expected = contract["sdk"], contract["deployment"], audit.PLATFORMS[platform]
    sdk_version = audit.version(audit.read_json(sdk / "SDKSettings.json")["Version"])
    executable = audit._target_artifact(probe, build)
    with executable.open("rb") as f:
        info = audit._stream_macho(f, 0, executable.stat().st_size, executable.name, expected, audit.MH_EXECUTE, deployment)
    if tuple(info["sdk"]) != sdk_version or tuple(info["minimum_os"]) != deployment:
        raise ValueError("Native probe SDK/deployment mismatch")
    for name in info["dylibs"]:
        audit._load_install_name(name, sdk, platform)
    flags, archives, frameworks = audit._link_contract(probe, build, prefix, sdk, platform, deployment)
    omc = verify_omc(prefix, platform, archives)
    if prefix / "include" not in {Path(header) for header in headers}:
        raise ValueError("Qualified OpenMeshCraft include directory is missing from the link graph")
    native_archive = audit._target_artifact(target, build)
    forced = {Path(f[len("-Wl,-force_load,"):]) for f in flags if f.startswith("-Wl,-force_load,")}
    required = {native_archive, audit._target_artifact(targets["libslic3r"], build), audit._target_artifact(targets["libslic3r_cgal"], build)}
    if not required <= forced or native_archive not in archives:
        raise ValueError("Probe must force-load native and complete computational code")
    source_paths = sorted((NATIVE / "core").glob("*"))
    source_paths = [p for p in source_paths if p.is_file()]
    if any(p.stat().st_mtime_ns > executable.stat().st_mtime_ns for p in [*source_paths, *archives]):
        raise ValueError("Native probe stale relative to source or libraries")
    audited = [audit._audit_archive(path, expected, deployment, sdk_version) for path in archives]
    if sdk_zero_provenance is None and dependency_build is not None:
        from native_sdk_provenance import collect
        sdk_zero_provenance = collect(dependency_build, audited, prefix, sdk, platform, deployment)
    provenance = audit._sdk_zero_provenance(sdk_zero_provenance, audited, build, prefix, sdk, platform, deployment)
    result = {"qualified_link": True, "platform": platform, "architecture": "arm64",
              "source_commit": audit.PIN, "version": audit.VERSION,
              "generated_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
              "link_probe": str(executable), "link_probe_sha256": audit.digest(executable), "probe_macho": info,
              "archives": audited, "link_flags": flags, "frameworks": frameworks,
              "headers": [str(p) for p in headers] + [str(NATIVE / "core")],
              "native_sources": {str(p): audit.digest(p) for p in source_paths},
              "reviewed_upstream_overlay": gcode_overlay,
              "reviewed_upstream_overlays": overlays,
              "patch_manifest_sha256": audit.digest(PATCH_MANIFEST), "openmeshcraft": omc,
              "targets": core_evidence, "file_api_hashes": baseline["_e0_reply_hashes"],
              "sdk_unrecorded_provenance": provenance,
              "limits": ["Link/platform audit only; runtime and output correctness require actual tests."]}
    (destination / "StudioLink.json").write_text(json.dumps(result, indent=2) + "\n")
    lines = ["// Qualified native adapter plus retained complete computational core.",
             "STUDIO_CORE_LINKED = 1", "E0_CORE_LINKED = 1", "E0_CORE_PLATFORM = " + platform,
             "CLANG_CXX_LANGUAGE_STANDARD = c++17",
             "HEADER_SEARCH_PATHS = $(inherited) " + " ".join(audit.xcquote(p) for p in result["headers"]),
             "STUDIO_CORE_LDFLAGS = " + " ".join(audit.xcquote(f) for f in flags)]
    audit._atomic_write(marker, "\n".join(lines) + "\n")
    print(json.dumps({"contract": str(destination / "StudioLink.json"), "archives": len(audited),
                      "members": sum(a["members"] for a in audited) if audited and isinstance(audited[0].get("members"), int) else "see contract"}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--platform", choices=("device", "simulator"), required=True)
    parser.add_argument("--build", type=Path)
    parser.add_argument("--prefix", type=Path)
    parser.add_argument("--upstream", type=Path)
    parser.add_argument("--harness", type=Path)
    parser.add_argument("--sdk-zero-provenance", type=Path)
    parser.add_argument("--dependency-build", type=Path, help="Collect compiler proof from the dependency build outputs")
    args = parser.parse_args()
    selected = args.platform
    if any((args.build, args.prefix, args.upstream)):
        if not all((args.build, args.prefix, args.upstream)):
            parser.error("--build, --prefix and --upstream must be supplied together")
        export(selected, args.build, args.prefix, args.upstream,
               args.harness or NATIVE / "core/native-build/harness-291", args.sdk_zero_provenance, args.dependency_build)
    else:
        # Keep the retained graph's audit path for historical qualification.
        export(selected, E0 / "build" / f"core-{selected}-291", E0 / "dependencies" / f"prefix-{selected}",
               E0 / "upstream-291", args.harness or E0 / "harness-291",
               args.sdk_zero_provenance or E0 / "dependencies" / f"{selected}-sdk-zero-provenance-291.json")
