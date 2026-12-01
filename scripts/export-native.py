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
    # The pinned upstream revision intentionally carries one reviewed local
    # move-transfer patch. Bind it explicitly rather than implying a clean tree.
    gcode = upstream / "src/libslic3r/GCode.cpp"
    patch = NATIVE / "core/patches/gcode-result-move.patch"
    gcode_overlay = {"path": str(gcode), "baseline_sha256": "8f39b0f2e8452651c3f40f65ee2d1184ee33889bed1699bad88ea747d5614f7d",
                     "sha256": audit.digest(gcode), "patch": str(patch), "patch_sha256": audit.digest(patch)}
    if (gcode_overlay["sha256"] != "14b9173e3fe9caccf08f714e7d53dbdae378c2e5e215f9792f339cb5c35ece65" or
        gcode_overlay["patch_sha256"] != "9ab0ce4ec91f5bd2ae9ea10f20a2e49db6859ae4b7ce82ac28424d0e7d7e6f5d"):
        raise ValueError("Reviewed upstream G-code overlay missing or changed")
    # A second reviewed patch: the G-code processor copied the last arc's points
    # into every straight move (gigabytes on a large print). Memory only; the
    # G-code written to disk is byte-identical with and without it.
    processor = upstream / "src/libslic3r/GCode/GCodeProcessor.cpp"
    processor_patch = NATIVE / "core/patches/gcodeprocessor-arc-points.patch"
    processor_overlay = {"path": str(processor), "baseline_sha256": "24e73b5e150a652faac79b9e26ea1ce9dfc9848388fe88db217fe489827971df",
                         "sha256": audit.digest(processor), "patch": str(processor_patch), "patch_sha256": audit.digest(processor_patch)}
    if (processor_overlay["sha256"] != "348815371f4b0c842ec2748a2168602895f84c1839057243e3c62cdd47d19845" or
        processor_overlay["patch_sha256"] != "a1e3e6d68a0a4095c5b63d2fa76411bbc9f6901dd189ca55912ae21a066588c4"):
        raise ValueError("Reviewed upstream G-code processor overlay missing or changed")
    # A third reviewed patch (12 Nov 2026): the travel check that decides on retraction inside infill
    # measured nearly every wall line of the layer for every sample, because the shared tree search
    # overflows a 32-bit square. The check now searches the same tree with the box distance in double.
    # Its answers are the same (568,894 checks compared bit for bit on the Mac); only the time changes.
    wall_patch = NATIVE / "core/patches/retract-wall-distance.patch"
    wall_overlays = []
    for relative, baseline_sha, patched_sha in (
            ("src/libslic3r/AABBTreeLines.hpp", "208348b29626c6bfbbeb0ab320fd6e897e5de12427dc21c1d60b985f2933adb4",
             "232f9a6b9094a4d8d1468f5860badc546d0d49b10a19c8f03c12517dedbef79f"),
            ("src/libslic3r/GCode/RetractWhenCrossingPerimeters.cpp", "46bf9880773887d71df72e85f647e4981bb2870632c8d571e6034723b4f01f2d",
             "1a58c190c64287b959067192cba940f38a2461c2e8ecd2c585f6aa33b553cb85")):
        overlay = {"path": str(upstream / relative), "baseline_sha256": baseline_sha, "sha256": audit.digest(upstream / relative),
                   "patch": str(wall_patch), "patch_sha256": audit.digest(wall_patch)}
        if overlay["sha256"] != patched_sha or overlay["patch_sha256"] != "da9ceab5e3bf4875331ad362f74d2547c36d7f249eaefa1ec2e533e7ef35efff":
            raise ValueError("Reviewed upstream wall-distance overlay missing or changed")
        wall_overlays.append(overlay)
    # Two single-thread stretches of Bambu's engine, spread over the slice's workers (12 Nov 2026).
    # Organic support: the per-layer cross-sections and "floating sheath" feeds of the lightning fill.
    # Infill: each island's share of the layer's no-overlap area. Every item is the same computation
    # on the same inputs as before, gathered in the original order; only the time changes. Checked on
    # the Mac: the support lists point for point against Bambu's own loops run in the same slice
    # (0 different on every run), the infill by byte-identical G-code on projects that repeat.
    side_by_side_overlays = []
    for relative, baseline_sha, patched_sha, name, patch_sha in (
            # organic-lightning-layers.patch (TreeSupport3D.cpp) is gone: Bambu Studio 2.9.1 runs those two
            # loops in parallel itself.
            ("src/libslic3r/Fill/Fill.cpp", "e6a4785de13b7917d909088f90f0dc6624ae56fc82b7bb9839b3bd95ad5c6aa0",
             "bba64041595a8ba0bd840c52fac5bcc3fe84c03159ec211cccbd03f504c29aa3", "infill-islands.patch",
             "6185980e2efaebd563a0b8e0c2d7be7c7dd7f834cbd208505adbc4adde7b583b"),
            # Supports over cooldown areas: bounding boxes first, the same overlap test for the pairs that
            # meet. Ported to 2.9.1's code (13 Nov 2026) and proven again there, old and new answer side by
            # side in the same slice: 89,978 answers on three projects, 0 different.
            ("src/libslic3r/Support/SupportCommon.cpp", "e3611b729e9ff4a86e5ef89aea842bf6031afb1bece8322f49eb88075773af6d",
             "c8ecacf8805801558f2f17da0bb3afd70790c44313bc31ba74301fd4b454e180", "support-cooldown-overlap.patch",
             "691bc716ad5526f97d8f0ba5f4b3c87110351117273d189a510c9282d262aaba"),
            # Print package: the G-code member was deflated on one core (most of the package step on a
            # large print). It is deflated in 4 MB pieces, several at once, written in order through the
            # same staged entry. Same contents, same entry layout, same level; the stored bytes differ
            # (0.03 percent larger). Checked with the app's verifier, zlib and Info-ZIP.
            ("src/libslic3r/Format/bbs_3mf.cpp", "1d6f4a20f502b7b27193566e2c9bbde699fc6dc0cf8b9cae95eb8c5ccf27ce3d",
             "585960eab5c74a4901cec4e611979dfecae7fd2d6fc957d55b4c7270ab7d4568", "package-gcode-pieces.patch",
             "b3093ac5b63f3d0cba66b1ae019d54c481e01d61b098dc74c0bf4fec76be3432")):
        patch = NATIVE / "core/patches" / name
        overlay = {"path": str(upstream / relative), "baseline_sha256": baseline_sha, "sha256": audit.digest(upstream / relative),
                   "patch": str(patch), "patch_sha256": audit.digest(patch)}
        if overlay["sha256"] != patched_sha or overlay["patch_sha256"] != patch_sha:
            raise ValueError("Reviewed upstream side-by-side overlay missing or changed: " + name)
        side_by_side_overlays.append(overlay)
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
              "reviewed_upstream_overlays": [gcode_overlay, processor_overlay, *wall_overlays, *side_by_side_overlays],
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
