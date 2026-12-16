#!/usr/bin/env python3
"""Prepare/validate an explicit runtime overlay; never replace a Core export."""
import argparse
import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess

NATIVE = Path(__file__).resolve().parents[1]  # this work copy (native, or a worktree beside it)
PIN = "56a57d00a591360cf41bf21383915ee5bf357be5"
DESCRIPTOR = NATIVE / "Studio/RuntimeDependencies.json"
AUDITOR = NATIVE / "core/native-build/tools/export_core.py"
TLS_PROBE = NATIVE / "core/native-build/tools/CombinedTLSProbe.cpp"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    value = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def audit_module():
    spec = importlib.util.spec_from_file_location("studio_runtime_core_audit", AUDITOR)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_descriptor(path=None):
    path = Path(path or DESCRIPTOR).resolve()
    require(path.is_file(), "Runtime dependency descriptor is missing")
    data = json.loads(path.read_text())
    require(data.get("schema_version") == 1 and type(data.get("enabled")) is bool, "Invalid runtime descriptor schema")
    require(data.get("product") == "PrinterFileTransfer" and data.get("binary_module") == "PrinterOpenSSL", "Unsupported runtime product")
    require(data.get("minimum_ios") == "26.0" and data.get("sdk") == "27.0", "Unsupported runtime deployment/SDK")
    return path, data


def descriptor_configuration_digest(data):
    # Owner activation is a separate policy gate. Turning it on does not alter
    # the qualified binary graph; every dependency/configuration field does.
    configuration = {key: value for key, value in data.items() if key != "enabled"}
    return hashlib.sha256(json.dumps(configuration, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def dependency_manifest(data):
    qualified = NATIVE / data["binary_manifest"]
    if qualified.is_file():
        require(digest(qualified) == data["binary_manifest_sha256"], "Modern binary qualification manifest changed")
        return qualified
    from native_inputs import OPENSSL_ARCHIVE_SHA256
    generated = NATIVE / data["xcframework"] / "SourceBuildManifest.json"
    require(generated.is_file(), "Build the pinned transport framework with scripts/build-printer-openssl.py")
    manifest = json.loads(generated.read_text())
    require(manifest.get("source_archive_sha256") == OPENSSL_ARCHIVE_SHA256
            and manifest.get("builder_sha256") == digest(NATIVE / "scripts/build-printer-openssl.py"),
            "Transport framework source build receipt differs from the pinned builder")
    return generated


def package_inputs(descriptor_path=None):
    """Exact local build inputs, excluding tests/build caches/verification logs."""
    path, data = read_descriptor(descriptor_path)
    paths = [path, dependency_manifest(data)]
    for relative in data["local_packages"]:
        package = (NATIVE / relative).resolve()
        require(package.is_dir() and package.is_relative_to(NATIVE / "Packages"), "Invalid local package root")
        paths += [package / "Package.swift"]
        if (package / "Package.resolved").is_file():
            paths.append(package / "Package.resolved")
        for directory in ("Sources", "Binary", "Licenses"):
            root = package / directory
            if root.exists():
                require(not any(item.is_symlink() for item in root.rglob("*")), "Linked runtime input directories/files require separate provenance")
                paths += [item for item in root.rglob("*") if item.is_file()]
    for item in paths:
        require(item.is_file() and not item.is_symlink(), "Missing or linked runtime build input: " + str(item))
        require(item.resolve().is_relative_to(NATIVE), "Runtime build input escapes native root")
    return {str(item): digest(item) for item in sorted(set(paths))}


def validate_base(platform):
    require(platform in ("device", "simulator"), "Invalid runtime platform")
    path = NATIVE / "build" / platform / "StudioLink.json"
    config = path.with_suffix(".xcconfig")
    data = json.loads(path.read_text())
    require(data.get("qualified_link") is True and data.get("source_commit") == PIN and
            data.get("platform") == platform and data.get("architecture") == "arm64", "Qualified pinned arm64 base contract required")
    require(data["probe_macho"]["minimum_os"] == [26, 0, 0] and data["probe_macho"]["sdk"] == [27, 0, 0], "Base OS/SDK must be 26/27")
    from native_inputs import PATCH_MANIFEST, reviewed_stack, verify_omc
    reviewed_stack()
    require(data.get("patch_manifest_sha256") == digest(PATCH_MANIFEST),
            "Engine patches changed. Rebuild the native archives and export a new link contract.")
    omc = data.get("openmeshcraft")
    require(isinstance(omc, dict) and isinstance(omc.get("prefix"), str),
            "Missing OpenMeshCraft provenance. Export a new native link contract.")
    prefix = Path(omc["prefix"])
    require(str(prefix / "include") in data["headers"] and
            verify_omc(prefix, platform, [item["path"] for item in data["archives"]]) == omc,
            "OpenMeshCraft qualification changed. Export a new native link contract.")
    for name, expected in data["native_sources"].items():
        require(digest(name) == expected, "Native source changed after base qualification: " + name)
    for archive in data["archives"]:
        require(digest(archive["path"]) == archive["sha256"], "Archive changed after base qualification: " + archive["path"])
    require(digest(data["link_probe"]) == data["link_probe_sha256"], "Base link probe changed")
    audit = audit_module()
    expected_config = "\n".join([
        "// Qualified native adapter plus retained complete computational core.",
        "STUDIO_CORE_LINKED = 1", "E0_CORE_LINKED = 1", "E0_CORE_PLATFORM = " + platform,
        "CLANG_CXX_LANGUAGE_STANDARD = c++17",
        "HEADER_SEARCH_PATHS = $(inherited) " + " ".join(audit.xcquote(value) for value in data["headers"]),
        "STUDIO_CORE_LDFLAGS = " + " ".join(audit.xcquote(value) for value in data["link_flags"])]) + "\n"
    require(config.read_text() == expected_config, "Base xcconfig differs from exported contract")
    return path, config, data


def dependency_slice(descriptor, platform):
    manifest_path = dependency_manifest(descriptor)
    manifest = json.loads(manifest_path.read_text())
    require(manifest.get("version") == "OpenSSL 3.5.9" and manifest.get("module") == "PrinterOpenSSL" and
            manifest.get("input_prefixes_modified") is False, "Unqualified modern dependency manifest")
    xcframework = NATIVE / descriptor["xcframework"]
    for relative, expected in manifest["xcframework_files"].items():
        require(digest(xcframework / relative) == expected, "Modern XCFramework input changed: " + relative)
    info = plistlib.loads((xcframework / "Info.plist").read_bytes())
    identifier = "ios-arm64-simulator" if platform == "simulator" else "ios-arm64"
    slices = [item for item in info["AvailableLibraries"] if item["LibraryIdentifier"] == identifier]
    require(len(slices) == 1, "Modern XCFramework slice missing or ambiguous")
    item = slices[0]
    require(item["SupportedArchitectures"] == ["arm64"] and item["SupportedPlatform"] == "ios" and
            item.get("SupportedPlatformVariant") == ("simulator" if platform == "simulator" else None) and
            item["LibraryPath"] == "libPrinterOpenSSL.a", "Wrong modern XCFramework slice")
    records = [record for record in manifest["slices"] if record["platform"] == platform]
    require(len(records) == 1 and records[0]["minimum_os"] == "26.0" and records[0]["architecture"] == "arm64", "Wrong modern slice qualification")
    archive = xcframework / identifier / item["LibraryPath"]
    require(digest(archive) == records[0]["combined_library_sha256"], "Modern combined archive changed")
    return archive, archive.parent / item["HeadersPath"], records[0], manifest_path


def overlay_flags(base, modern):
    old = [item for item in base["archives"] if Path(item["path"]).name == "libcrypto.a"]
    require(len(old) == 1, "Expected exactly one base crypto archive")
    require(not any(Path(item["path"]).name == "libssl.a" for item in base["archives"]), "Unexpected base SSL archive")
    flags = list(base["link_flags"])
    require(flags.count(old[0]["path"]) == 1, "Unexpected base crypto link spelling")
    flags.remove(old[0]["path"])
    require(not any("libcrypto" in value or "libssl" in value or "PrinterOpenSSL" in value for value in flags), "Mixed crypto/SSL link flags")
    forced = {Path(value.removeprefix("-Wl,-force_load,")).name for value in flags if value.startswith("-Wl,-force_load,")}
    require({"libStudioCore.a", "liblibslic3r.a", "liblibslic3r_cgal.a"}.issubset(forced), "Full Core force-load requirements missing")
    # The app gets this exact archive once via its local SwiftPM binary target.
    # Only the standalone qualification probe adds an explicit archive path.
    return flags, [*flags, str(modern)], old[0]


def overlay_xcconfig(data, contract_path):
    audit = audit_module()
    return "\n".join([
        "// Qualified runtime overlay; original Core/CMake export is unchanged.",
        "STUDIO_CORE_LINKED = 1", "E0_CORE_LINKED = 1", "E0_CORE_PLATFORM = " + data["platform"],
        "STUDIO_RUNTIME_OVERLAY_LINKED = 1", "STUDIO_RUNTIME_OVERLAY_CONTRACT = " + str(contract_path),
        "CLANG_CXX_LANGUAGE_STANDARD = c++17", "IPHONEOS_DEPLOYMENT_TARGET = 26.0", "ARCHS = arm64",
        "HEADER_SEARCH_PATHS = $(inherited) " + " ".join(('"$(BUILT_PRODUCTS_DIR)/include"' if value == "$(BUILT_PRODUCTS_DIR)/include" else audit.xcquote(value)) for value in data["headers"]),
        "STUDIO_CORE_LDFLAGS = " + " ".join(audit.xcquote(value) for value in data["app_link_flags"])]) + "\n"


def prepare(platform, output, descriptor_path=None):
    descriptor_path, descriptor = read_descriptor(descriptor_path)
    base_path, base_config, base = validate_base(platform)
    modern, headers, record, manifest_path = dependency_slice(descriptor, platform)
    app_flags, probe_flags, removed = overlay_flags(base, modern)
    inputs = package_inputs(descriptor_path)
    audit = audit_module()
    modern_audit = audit._audit_archive(modern, audit.PLATFORMS[platform], (26, 0, 0), (27, 0, 0))
    require(modern_audit["members"] == record["preserved_object_members"], "Modern combined archive member count changed")
    require(modern_audit["minimum_os_values"] == [[26, 0, 0]], "Modern archive deployment mismatch")
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=False)
    source = TLS_PROBE
    executable = output / "StudioRuntimeLinkProbe"
    sdk_name = "iphonesimulator" if platform == "simulator" else "iphoneos"
    sdk = Path(subprocess.check_output(["xcrun", "--sdk", sdk_name, "--show-sdk-path"], text=True).strip())
    command = ["xcrun", "--sdk", sdk_name, "clang++", "-std=c++17", "-target",
        "arm64-apple-ios26.0" + ("-simulator" if platform == "simulator" else ""), "-isysroot", str(sdk),
        "-I" + str(headers), str(source), "-o", str(executable), *probe_flags, "-Wl,-map," + str(output / "link-map.txt")]
    with (output / "link.log").open("w") as log:
        result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, timeout=240)
    require(result.returncode == 0, "Runtime executable link failed: " + str(output / "link.log"))
    with executable.open("rb") as stream:
        macho = audit._stream_macho(stream, 0, executable.stat().st_size, executable.name, audit.PLATFORMS[platform], audit.MH_EXECUTE, (26, 0, 0))
    require(macho["minimum_os"] == [26, 0, 0] and macho["sdk"] == [27, 0, 0], "Runtime probe OS/SDK mismatch")
    for name in macho["dylibs"]:
        audit._load_install_name(name, sdk, platform)
    require(inputs == package_inputs(descriptor_path), "Runtime package inputs changed during qualification")
    validate_base(platform)
    data = {"schema_version": 1, "kind": "qualified_runtime_overlay", "qualified_link": True,
        "platform": platform, "architecture": "arm64", "source_commit": PIN,
        "created_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "base_contract": str(base_path), "base_contract_sha256": digest(base_path),
        "base_xcconfig": str(base_config), "base_xcconfig_sha256": digest(base_config),
        "descriptor": str(descriptor_path), "descriptor_sha256_at_qualification": digest(descriptor_path),
        "descriptor_configuration_sha256": descriptor_configuration_digest(descriptor),
        "package_inputs": {key: value for key, value in inputs.items() if key != str(descriptor_path)},
        "removed_base_crypto": removed, "modern_archive": modern_audit,
        "modern_source_pair": record["input_libraries"], "modern_binary_manifest": str(manifest_path),
        "modern_binary_manifest_sha256": digest(manifest_path), "link_provider": "SwiftPM PrinterOpenSSL binary target",
        "headers": ["$(BUILT_PRODUCTS_DIR)/include", *base["headers"]], "modern_headers": str(headers), "app_link_flags": app_flags, "probe_link_flags": probe_flags,
        "native_sources": base["native_sources"], "probe_command": command,
        "link_probe": str(executable), "link_probe_sha256": digest(executable), "probe_macho": macho,
        "probe_source": str(source), "probe_source_sha256": digest(source),
        "preparer": str(Path(__file__).resolve()), "preparer_sha256": digest(__file__),
        "archive_auditor": str(AUDITOR),
        "archive_auditor_sha256": digest(AUDITOR),
        "retained_base_archives": [item for item in base["archives"] if item != removed],
        "base_cmake_provenance_preserved": True, "app_integrated": False, "network_calls": 0}
    data["probe_link_audit"] = audit_link_map(data, output / "link-map.txt")
    contract = output / "StudioRuntimeLink.json"
    contract.write_text(json.dumps(data, indent=2) + "\n")
    contract.with_suffix(".xcconfig").write_text(overlay_xcconfig(data, contract))
    validate_overlay(contract, platform, require_enabled=False)
    return contract


def validate_overlay(contract, platform, require_enabled=True):
    contract = Path(contract).resolve()
    require(contract.is_file(), "Qualified runtime overlay is missing: " + str(contract))
    data = json.loads(contract.read_text())
    require(data.get("schema_version") == 1 and data.get("kind") == "qualified_runtime_overlay" and
            data.get("qualified_link") is True and data.get("platform") == platform and
            data.get("architecture") == "arm64" and data.get("source_commit") == PIN, "Invalid runtime overlay")
    descriptor_path, descriptor = read_descriptor(data["descriptor"])
    require(descriptor_path == DESCRIPTOR.resolve(), "Runtime overlay must use the app dependency descriptor")
    require(not require_enabled or descriptor["enabled"], "Runtime dependency is not enabled; owner review is required")
    require(descriptor_configuration_digest(descriptor) == data["descriptor_configuration_sha256"], "Runtime dependency configuration changed")
    base_path, base_config, base = validate_base(platform)
    require(str(base_path) == data["base_contract"] and digest(base_path) == data["base_contract_sha256"], "Base contract changed; requalify runtime overlay")
    require(str(base_config) == data["base_xcconfig"] and digest(base_config) == data["base_xcconfig_sha256"], "Base xcconfig changed; requalify runtime overlay")
    modern, headers, record, manifest_path = dependency_slice(descriptor, platform)
    require(str(modern) == data["modern_archive"]["path"] and digest(modern) == data["modern_archive"]["sha256"], "Modern archive changed; requalify runtime overlay")
    app_flags, probe_flags, removed = overlay_flags(base, modern)
    require(app_flags == data["app_link_flags"] and probe_flags == data["probe_link_flags"] and removed == data["removed_base_crypto"], "Runtime overlay link flags changed")
    require(record["input_libraries"] == data["modern_source_pair"], "Modern SSL/crypto source pair changed")
    require(data["headers"] == ["$(BUILT_PRODUCTS_DIR)/include", *base["headers"]] and
            data["modern_headers"] == str(headers), "Staged modern headers must precede the original dependency headers")
    require(data["native_sources"] == base["native_sources"] and
            data["retained_base_archives"] == [item for item in base["archives"] if item != removed], "Retained Core provenance changed")
    require(data["modern_binary_manifest"] == str(manifest_path) and
            data["modern_binary_manifest_sha256"] == digest(manifest_path), "Modern qualification reference changed")
    require(data["modern_archive"]["members"] == record["preserved_object_members"] and
            data["modern_archive"]["minimum_os_values"] == [[26, 0, 0]] and
            data["probe_macho"]["minimum_os"] == [26, 0, 0] and
            data["probe_macho"]["sdk"] == [27, 0, 0], "Runtime qualification metadata changed")
    current_inputs = package_inputs(descriptor_path)
    current_inputs.pop(str(descriptor_path))
    require(current_inputs == data["package_inputs"], "Local package sources/resources/artifacts changed; requalify runtime overlay")
    require(digest(data["link_probe"]) == data["link_probe_sha256"] and digest(data["probe_source"]) == data["probe_source_sha256"], "Runtime qualification executable/source changed")
    require(digest(data["preparer"]) == data["preparer_sha256"] and digest(data["archive_auditor"]) == data["archive_auditor_sha256"], "Runtime qualification audit code changed")
    require(audit_link_map(data, data["probe_link_audit"]["link_map"]) == data["probe_link_audit"], "Runtime probe link map changed")
    require(contract.with_suffix(".xcconfig").read_text() == overlay_xcconfig(data, contract), "Runtime xcconfig differs from qualified overlay")
    return data, contract.with_suffix(".xcconfig")


def select_contract(platform, explicit=None):
    descriptor_path, descriptor = read_descriptor()
    require(descriptor["enabled"], "Runtime dependency integration is staged; owner review must enable RuntimeDependencies.json")
    path = Path(explicit).resolve() if explicit else NATIVE / descriptor["overlays"][platform]
    data, config = validate_overlay(path, platform)
    return Path(path), config, data


def validate_build_environment():
    require(os.environ.get("STUDIO_RUNTIME_OVERLAY_LINKED") == "1", "PrinterFileTransfer requires a qualified runtime overlay; base crypto cannot be mixed")
    platform = {"iphoneos": "device", "iphonesimulator": "simulator"}.get(os.environ.get("PLATFORM_NAME"))
    require(platform is not None, "Unsupported runtime build platform")
    path = os.environ.get("STUDIO_RUNTIME_OVERLAY_CONTRACT", "")
    require(path, "Runtime overlay contract setting is missing")
    data, _ = validate_overlay(path, platform)
    products = os.environ.get("BUILT_PRODUCTS_DIR", "")
    require(products, "Runtime staged product directory is missing")
    validate_staged_headers(data, Path(products) / "include")


def validate_staged_headers(data, staged):
    # Xcode copies the selected static XCFramework Headers here. Use that one
    # Clang module, not a second raw module.modulemap in a global include path.
    source = Path(data["modern_headers"])
    for item in source.rglob("*"):
        if item.is_file():
            candidate = Path(staged) / item.relative_to(source)
            require(candidate.is_file() and digest(candidate) == digest(item),
                    "Staged modern header/module differs from qualified package: " + str(item.relative_to(source)))


def audit_link_map(data, link_map):
    """Prove a real executable loaded one qualified combined archive and Core."""
    # C++ symbol spellings can contain non-UTF8 bytes. Archive paths are still
    # resolved/hash-checked, so undecodable path bytes fail closed.
    text = Path(link_map).read_text(errors="replace")
    require("libcrypto.a(" not in text and "libssl.a(" not in text, "App loaded a separate crypto/SSL archive")
    paths = set(re.findall(r"\]\s+(.+?libPrinterOpenSSL\.a)\(", text))
    require(len(paths) == 1, "App must load exactly one combined PrinterOpenSSL archive")
    linked = Path(next(iter(paths)))
    require(digest(linked) == data["modern_archive"]["sha256"], "App linked a different modern archive")
    require(all(name + "(" in text for name in ("libStudioCore.a", "liblibslic3r.a", "liblibslic3r_cgal.a")), "App link map lacks complete computational Core")
    return {"linked_modern_archive": str(linked), "linked_modern_sha256": digest(linked),
            "link_map": str(link_map), "link_map_sha256": digest(link_map)}


def require_single_app_image(app):
    app = Path(app)
    require(not list(app.glob("*.dylib")), "App debug/secondary dylib requires separate qualification")
    require(not list((app / "Frameworks").glob("*")), "Embedded framework/dylib requires separate qualification")


def validate_app_image(macho, app, sdk):
    """The current runtime graph is static in the main executable, with SDK loads only."""
    require_single_app_image(app)
    require(macho["minimum_os"] == [26, 0, 0] and macho["sdk"] == [27, 0, 0], "App OS/SDK mismatch")
    stubs = {}
    for name in macho["dylibs"]:
        require(".." not in Path(name).parts and
                (name.startswith("/usr/lib/") or name.startswith("/System/Library/Frameworks/")),
                "Non-Apple app image requires separate qualification: " + name)
        stub = (Path(sdk) / name.lstrip("/")).with_suffix(".tbd")
        require(stub.is_file(), "Loaded app library has no matching Apple SDK stub: " + name)
        stubs[name] = {"path": str(stub), "sha256": digest(stub)}
    return {"layout": "single_main_executable", "sdk_stubs": stubs, "non_apple_loaded_images": []}


def audit_app_link(data, link_map, app):
    """Prove the app loaded the selected archive, pinned resource and notice."""
    require_single_app_image(app)
    result = audit_link_map(data, link_map)
    resources = list(Path(app).rglob("PrinterFileTransfer_CameraTrustPolicy.bundle/printer.cer"))
    root_resource = Path(app) / "PrinterFileTransfer_CameraTrustPolicy.bundle/printer.cer"
    test_resource = Path(app) / "PlugIns/StudioModelTests.xctest/PrinterFileTransfer_CameraTrustPolicy.bundle/printer.cer"
    require(root_resource.is_file(), "Pinned trust resource bundle is missing from app root")
    require(all(item in (root_resource, test_resource) for item in resources), "Pinned trust resource occurs outside the known app/test host paths")
    original = NATIVE / "Packages/PrinterFileTransfer/Sources/CameraTrustPolicy/Resources/printer.cer"
    require(all(digest(item) == digest(original) for item in resources), "Bundled printer trust anchor differs from qualified package")
    licenses = list(Path(app).rglob("Licenses/OpenSSL-LICENSE.txt"))
    require(len(licenses) == 1, "OpenSSL license bundle is missing or ambiguous")
    require(digest(licenses[0]) == digest(NATIVE / "Packages/PrinterFileTransfer/Licenses/OpenSSL-LICENSE.txt"),
            "Bundled OpenSSL license differs from qualified package")
    result.update(trust_resource=str(root_resource), trust_resource_sha256=digest(root_resource),
                  test_host_resource_copies={str(item): digest(item) for item in resources if item != root_resource},
                  license_resource=str(licenses[0]), license_resource_sha256=digest(licenses[0]))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prepare", "validate", "validate-build-env"])
    parser.add_argument("--platform", choices=["device", "simulator"])
    parser.add_argument("--output", type=Path)
    parser.add_argument("--contract", type=Path)
    parser.add_argument("--allow-disabled", action="store_true")
    args = parser.parse_args()
    try:
        if args.action == "validate-build-env":
            validate_build_environment()
        elif args.action == "prepare":
            require(args.platform and args.output, "prepare requires --platform and a new --output directory")
            print(prepare(args.platform, args.output))
        else:
            require(args.platform and args.contract, "validate requires --platform and --contract")
            validate_overlay(args.contract, args.platform, require_enabled=not args.allow_disabled)
        return 0
    except Exception as error:
        print("Runtime link validation failed: " + str(error))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
