#!/usr/bin/env python3
"""Strict E0 ARM64 link-contract audit. Synthetic tests are not functional proof."""
from __future__ import annotations
import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shlex
import struct
import subprocess
import tempfile
from pathlib import Path

PIN = "56a57d00a591360cf41bf21383915ee5bf357be5"
VERSION = "02.09.01.70"
ARM64, MH_OBJECT, MH_EXECUTE = 0x0100000C, 1, 2
PLATFORMS = {"macos": 1, "device": 2, "simulator": 7}
SDK_NAMES = {"macos": "macosx", "device": "iphoneos", "simulator": "iphonesimulator"}
DESKTOP_FRAMEWORKS = {"AppKit", "IOKit", "OpenGL", "GLKit", "Carbon", "Cocoa", "CoreServices"}
SDK_FRAMEWORKS = {"Foundation", "ModelIO", "UIKit", "CoreFoundation", "CoreGraphics", "CoreText", "Security", "Metal", "Accelerate"}
SDK_LIBRARIES = {"System", "c++", "c++abi", "objc", "dl", "m", "pthread", "resolv", "iconv", "z", "bz2"}
AR_METADATA = {"/", "//", "/SYM64/", "__.SYMDEF", "__.SYMDEF SORTED", "__.SYMDEF_64", "__.SYMDEF_64 SORTED"}
REQUIRED_TARGETS = {"E0LinkProbe": "EXECUTABLE", "E0CoreHarness": "STATIC_LIBRARY", "libslic3r": "STATIC_LIBRARY", "libslic3r_cgal": "STATIC_LIBRARY"}


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(65536), b""):
            value.update(block)
    return value.hexdigest()


def read_json(path):
    result = json.loads(path.read_text())
    if not isinstance(result, dict):
        raise ValueError(f"Expected JSON object: {path}")
    return result


def version(value):
    if not re.fullmatch(r"\d+(?:\.\d+){0,2}", value):
        raise ValueError(f"Invalid OS/SDK version: {value}")
    return tuple(([int(part) for part in value.split(".")] + [0, 0])[:3])


def encoded_version(value):
    return value >> 16, (value >> 8) & 255, value & 255


def _macho_info(blob, label, total_size=None):
    total_size = len(blob) if total_size is None else total_size
    if len(blob) < 32 or blob[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError(f"{label}: not plain little-endian 64-bit Mach-O; fat/bitcode require separate provenance")
    _, cpu, subtype, filetype, count, command_bytes, _, _ = struct.unpack_from("<8I", blob)
    if cpu != ARM64 or (subtype & 0xFFFFFF) not in {0, 1}:
        raise ValueError(f"{label}: ARM64 (not ARM64e/x86_64) required")
    if filetype not in {MH_OBJECT, MH_EXECUTE}:
        raise ValueError(f"{label}: expected object/executable Mach-O, got type {filetype}")
    if command_bytes > total_size - 32 or command_bytes > len(blob) - 32 or count * 8 > command_bytes:
        raise ValueError(f"{label}: invalid/truncated load-command table")
    offset, end, records, dylibs = 32, 32 + command_bytes, [], []
    for _ in range(count):
        if offset + 8 > end:
            raise ValueError(f"{label}: truncated load command")
        command, length = struct.unpack_from("<II", blob, offset)
        if length < 8 or length % 8 or offset + length > end:
            raise ValueError(f"{label}: invalid load-command size")
        if command == 0x32:
            if length < 24:
                raise ValueError(f"{label}: truncated LC_BUILD_VERSION")
            platform, minimum, sdk, tools = struct.unpack_from("<4I", blob, offset + 8)
            if 24 + tools * 8 > length:
                raise ValueError(f"{label}: truncated LC_BUILD_VERSION tools")
            records.append((platform, encoded_version(minimum), encoded_version(sdk)))
        elif command == 0x24:
            if length < 16:
                raise ValueError(f"{label}: truncated LC_VERSION_MIN_MACOSX")
            minimum, sdk = struct.unpack_from("<2I", blob, offset + 8)
            records.append((1, encoded_version(minimum), encoded_version(sdk)))
        elif command == 0x25:
            raise ValueError(f"{label}: ambiguous legacy iPhoneOS platform")
        elif command in {0xC, 0x80000018, 0x8000001F, 0x20, 0x80000023}:
            if length < 24:
                raise ValueError(f"{label}: truncated dylib command")
            name_offset = struct.unpack_from("<I", blob, offset + 8)[0]
            if name_offset < 24 or name_offset >= length:
                raise ValueError(f"{label}: invalid dylib name offset")
            raw = blob[offset + name_offset:offset + length]
            if b"\0" not in raw:
                raise ValueError(f"{label}: unterminated dylib name")
            dylibs.append(raw.split(b"\0", 1)[0].decode("utf-8"))
        offset += length
    if offset != end or len(records) != 1:
        raise ValueError(f"{label}: missing/duplicate/conflicting platform commands")
    platform, minimum, sdk = records[0]
    if minimum == (0, 0, 0) or (sdk != (0, 0, 0) and minimum > sdk):
        raise ValueError(f"{label}: invalid minimum OS / SDK relationship")
    return {"cpu": "arm64", "cpu_subtype": subtype, "filetype": filetype, "platform": platform,
            "minimum_os": list(minimum), "sdk": list(sdk), "dylibs": dylibs}


def macho_platform(blob: bytes, label: str) -> int:
    """Preserved helper signature; validates ARM64 CPU and load-command bounds."""
    return _macho_info(blob, label)["platform"]


def _stream_macho(stream, offset, size, label, expected, filetype, deployment=None):
    stream.seek(offset)
    header = stream.read(32)
    if len(header) != 32:
        raise ValueError(f"{label}: truncated Mach-O header")
    command_bytes = struct.unpack_from("<I", header, 20)[0]
    if command_bytes > size - 32:
        raise ValueError(f"{label}: commands exceed member/file bounds")
    result = _macho_info(header + stream.read(command_bytes), label, size)
    if result["platform"] != expected or result["filetype"] != filetype:
        raise ValueError(f"{label}: wrong Apple platform or Mach-O file type")
    if deployment is not None and tuple(result["minimum_os"]) > deployment:
        raise ValueError(f"{label}: minimum OS exceeds app deployment")
    return result


def _audit_archive(path, expected, deployment=None, sdk_version=None):
    count, minima, sdk_values, unrecorded, total, long_names = 0, set(), set(), [], path.stat().st_size, b""
    with path.open("rb") as stream:
        if stream.read(8) != b"!<arch>\n":
            raise ValueError(f"{path}: expected normal static archive")
        offset = 8
        while offset < total:
            stream.seek(offset)
            header = stream.read(60)
            if len(header) != 60 or header[58:60] != b"`\n":
                raise ValueError(f"{path}: malformed archive header")
            size_text = header[48:58].decode("ascii").strip()
            if not size_text.isdecimal():
                raise ValueError(f"{path}: invalid archive member size")
            size, name = int(size_text), header[:16].decode("ascii").strip()
            start, payload_size = offset + 60, size
            if start + size > total:
                raise ValueError(f"{path}: truncated archive member")
            if name.startswith("#1/"):
                length = name[3:]
                if not length.isdecimal() or int(length) > size:
                    raise ValueError(f"{path}: invalid BSD extended name")
                length = int(length)
                name = stream.read(length).decode("utf-8").rstrip("\0")
                start, payload_size = start + length, size - length
            elif name == "//":
                long_names = stream.read(size)
            elif re.fullmatch(r"/\d+", name):
                index = int(name[1:])
                if index >= len(long_names):
                    raise ValueError(f"{path}: invalid GNU long-name index")
                name = long_names[index:].split(b"/\n", 1)[0].decode("utf-8")
            elif name not in AR_METADATA:
                name = name.removesuffix("/")
            if name not in AR_METADATA:
                info = _stream_macho(stream, start, payload_size, f"{path.name}:{name}", expected, MH_OBJECT, deployment)
                if info["dylibs"]:
                    raise ValueError(f"{path.name}:{name}: unexpected object dylib commands")
                minima.add(tuple(info["minimum_os"]))
                sdk_values.add(tuple(info["sdk"]))
                if info["sdk"] == [0, 0, 0]:
                    unrecorded.append(name)
                elif sdk_version is not None and tuple(info["sdk"]) != sdk_version:
                    raise ValueError(f"{path.name}:{name}: recorded SDK differs from selected SDK")
                count += 1
            offset += 60 + size + size % 2
            if offset > total:
                raise ValueError(f"{path}: missing archive alignment padding")
    if not count:
        raise ValueError(f"{path}: no audited ARM64 object members")
    return {"path": str(path), "members": count, "bytes": total, "sha256": digest(path),
            "minimum_os_values": [list(item) for item in sorted(minima)],
            "sdk_values": [list(item) for item in sorted(sdk_values)],
            "sdk_unrecorded_members": unrecorded}


def audit_archive(path: Path, expected: int) -> int:
    return _audit_archive(path, expected)["members"]


def inside(path, roots, description):
    path = path.resolve(strict=True)
    if not any(path.is_relative_to(root.resolve(strict=True)) for root in roots):
        raise ValueError(f"{description} escaped declared roots: {path}")
    return path


def read_probe(build):
    reply = build / ".cmake/api/v1/reply"
    indices = sorted(reply.glob("index-*.json"), key=lambda path: path.stat().st_mtime_ns)
    if not indices:
        raise ValueError("Missing CMake File API reply; request codemodel-v2 before configuring")
    index = read_json(indices[-1])
    refs = [item for item in index.get("objects", []) if item.get("kind") == "codemodel" and item.get("version", {}).get("major") == 2]
    if len(refs) != 1:
        raise ValueError("Expected one complete codemodel-v2 reply")
    model_path = inside(reply / refs[0]["jsonFile"], [reply], "CMake reply")
    model = read_json(model_path)
    if Path(model.get("paths", {}).get("build", "")).resolve() != build:
        raise ValueError("Codemodel build path differs from requested build")
    configs = [item for item in model.get("configurations", []) if item.get("name") == "Release"]
    if len(configs) != 1:
        raise ValueError("A complete Release configuration is required")
    targets, reply_paths = {}, [indices[-1], model_path]
    for entry in configs[0].get("targets", []):
        name = entry.get("name")
        if not name or name in targets:
            raise ValueError("Invalid/duplicate CMake target entry")
        target_path = inside(reply / entry["jsonFile"], [reply], "CMake target reply")
        target = read_json(target_path)
        if target.get("name") != name or target.get("id") != entry.get("id"):
            raise ValueError(f"CMake target identity mismatch: {name}")
        targets[name] = target
        reply_paths.append(target_path)
    for name, kind in REQUIRED_TARGETS.items():
        if name not in targets or targets[name].get("type") != kind:
            raise ValueError(f"Required {kind} target missing: {name}")
    probe = targets["E0LinkProbe"]
    probe["_e0_codemodel_paths"] = model["paths"]
    probe["_e0_reply_hashes"] = {str(path): digest(path) for path in reply_paths}
    return probe, targets


def _contract(build, prefix, platform, upstream, harness):
    path, values = build / "core-configure-manifest.txt", {}
    for line in path.read_text().splitlines():
        if not line or "=" not in line:
            raise ValueError("Malformed configure contract")
        key, value = line.split("=", 1)
        if key in values:
            raise ValueError("Duplicate configure contract key")
        values[key] = value
    required = {"source_commit": PIN, "version": VERSION, "system": "Darwin" if platform == "macos" else "iOS",
                "arch": "arm64", "remote_log_key": "disabled", "OpenMeshCraft": "required", "GUI": "excluded",
                "build_type": "Release", "cxx_standard": "17"}
    for key, expected in required.items():
        if values.get(key) != expected:
            raise ValueError(f"Configure contract {key}={values.get(key)!r}, expected {expected!r}")
    if values.get("lto", "").upper() not in {"OFF", "FALSE", "0"}:
        raise ValueError("LTO must be disabled for this audit")
    for key, expected in {"prefix": prefix, "upstream": upstream, "harness": harness}.items():
        if not values.get(key) or Path(values[key]).resolve(strict=True) != expected:
            raise ValueError(f"Configure contract {key} differs from requested path")
    sdk = Path(values.get("sysroot", "")).resolve(strict=True)
    settings = read_json(sdk / "SDKSettings.json")
    expected_sdk = SDK_NAMES[platform]
    if settings.get("DefaultProperties", {}).get("PLATFORM_NAME") != expected_sdk or not settings.get("CanonicalName", "").startswith(expected_sdk):
        raise ValueError("SDK identity differs from requested platform")
    deployment = version(values.get("deployment", ""))
    if deployment > version(settings["Version"]):
        raise ValueError("Deployment exceeds SDK version")
    commit = subprocess.check_output(["git", "-C", str(upstream), "rev-parse", "HEAD"], text=True).strip()
    if commit != PIN or not re.search(r'set\(SLIC3R_VERSION\s+"' + re.escape(VERSION) + r'"\)', (upstream / "version.inc").read_text()):
        raise ValueError("Actual upstream Git HEAD/version differs from pinned source")
    return {"values": values, "sdk": sdk, "deployment": deployment, "path": path,
            "sha256": digest(path), "sdk_settings_sha256": digest(sdk / "SDKSettings.json")}


def _target_artifact(target, build):
    items = target.get("artifacts", [])
    if len(items) != 1 or not items[0].get("path"):
        raise ValueError(f"Expected one target artifact: {target.get('name')}")
    return inside(build / items[0]["path"], [build], "Target artifact")


def _validate_targets(probe, targets, build, prefix, sdk, upstream, harness, platform):
    source_root = Path(probe["_e0_codemodel_paths"]["source"]).resolve(strict=True)
    if source_root != harness.parent / "core-291":
        raise ValueError("CMake source directory differs from E0 core driver")
    by_id = {target["id"]: name for name, target in targets.items()}
    def reachable(name):
        result, todo = set(), [name]
        while todo:
            current = todo.pop()
            if current in result:
                continue
            result.add(current)
            for item in targets[current].get("dependencies", []):
                if item.get("id") not in by_id:
                    raise ValueError("Partial CMake dependency graph")
                todo.append(by_id[item["id"]])
        return result
    if not set(REQUIRED_TARGETS).issubset(reachable("E0LinkProbe")) or not {"libslic3r", "libslic3r_cgal"}.issubset(reachable("E0CoreHarness")):
        raise ValueError("Probe/harness required transitive core dependencies missing")
    expected_sources = {
        "E0LinkProbe": {harness.parent / "core-291/LinkProbe.cpp"},
        "E0CoreHarness": {harness / "CoreSliceHarness.cpp", harness / "NanoSVGImplementation.cpp"},
        "libslic3r": {upstream / "src/libslic3r" / name for name in ["Print.cpp", "PrintApply.cpp", "GCode.cpp", "Format/OBJ.cpp", "Format/bbs_3mf.cpp", "Format/STEP.cpp", "NSVGUtils.cpp"]},
        "libslic3r_cgal": {upstream / "src/libslic3r/MeshBooleanOpenMeshCraft.cpp"},
    }
    # These are real public/source/generated header inputs, not optional search
    # locations. Never turn their absence into a harmless include-path omission.
    required_headers = [harness / "CoreSliceHarness.hpp", upstream / "src/libslic3r/Print.hpp",
                        build / "upstream-src/libslic3r/libslic3r_version.h"]
    for path in required_headers:
        if not path.is_file():
            raise ValueError(f"Required facade/core header missing: {path}")
    generated_headers = required_headers[-1].parent
    headers, evidence = [], {}
    for name in REQUIRED_TARGETS:
        target = targets[name]
        source_paths = [(source_root / item["path"]).resolve(strict=True) for item in target.get("sources", [])]
        if not expected_sources[name].issubset(set(source_paths)) or any(source_paths.count(path) != 1 for path in expected_sources[name]):
            raise ValueError(f"Required retained source missing/duplicated: {name}")
        for path in expected_sources[name]:
            index = source_paths.index(path)
            item = target["sources"][index]
            group_index = item.get("compileGroupIndex")
            all_groups = target.get("compileGroups", [])
            if not isinstance(group_index, int) or group_index < 0 or group_index >= len(all_groups):
                raise ValueError(f"Retained source is not compiled: {path}")
            group = all_groups[group_index]
            if group.get("language") != "CXX" or index not in group.get("sourceIndexes", []):
                raise ValueError(f"Retained source compile-group association missing: {path}")
        artifact = _target_artifact(target, build)
        if name != "E0LinkProbe" and artifact.suffix != ".a":
            raise ValueError(f"Target is not a static archive: {name}")
        groups = [group for group in target.get("compileGroups", []) if group.get("language") == "CXX"]
        if not groups:
            raise ValueError(f"Missing C++ compile groups: {name}")
        included, omitted = set(), []
        for group in groups:
            defines = {item["define"] for item in group.get("defines", [])}
            if "E0_DISABLE_REMOTE_LOG_KEY=1" not in defines or (platform != "macos" and "E0_IPADOS=1" not in defines):
                raise ValueError(f"Missing log/platform definitions: {name}")
            if name in {"libslic3r", "libslic3r_cgal"} and "SLIC3R_ENABLE_OPENMESHCRAFT_BOOLEAN=1" not in defines:
                raise ValueError(f"Missing OpenMeshCraft backend definition: {name}")
            if name == "E0CoreHarness" and not any(item.startswith("E0_SOURCE_COMMIT=") and item.split("=", 1)[1].replace('\\"', '"').strip('"') == PIN for item in defines):
                raise ValueError("Missing/different harness source definition")
            command = [token for fragment in group.get("compileCommandFragments", []) for token in shlex.split(fragment["fragment"])]
            if not {"-fsigned-char", "-fexceptions", "-frtti"}.issubset(command) or any(token in command for token in ["-funsigned-char", "-fno-exceptions", "-fno-rtti", "-ffast-math"]):
                raise ValueError(f"Required signed-char/exception/RTTI flags differ: {name}")
            standard = group.get("languageStandard", {}).get("standard")
            if standard is None:
                matches = [re.fullmatch(r"-std=(?:gnu\+\+|c\+\+)(\d+)", token) for token in command]
                standard = next((match[1] for match in reversed(matches) if match), None)
            if standard not in {"17", "20", "23", "26"} or any("flto" in token for token in command) or any(token.startswith("-stdlib=") and token != "-stdlib=libc++" for token in command):
                raise ValueError(f"Required C++17+ / no-LTO compile contract differs: {name}")
            for item in group.get("includes", []):
                raw = Path(item["path"])
                path = raw.resolve(strict=False)
                if not any(path.is_relative_to(root) for root in [harness.parent, upstream, build, prefix, sdk]):
                    raise ValueError(f"Target include escaped declared roots: {path}")
                # Clang ignores nonexistent -I directories. A completed probe
                # cannot have read headers from them, and exporting them adds no
                # usable app search path. Preserve the original File API group
                # plus explicit omission evidence instead of fabricating a dir.
                try:
                    path.stat()
                except FileNotFoundError:
                    omission = {"path": str(raw), "resolved_path": str(path),
                                "reason": "Nonexistent compile-search directory; compiler ignores it; omitted from app header search paths."}
                    if omission not in omitted:
                        omitted.append(omission)
                    continue
                if not path.is_dir():
                    raise ValueError("Include path is not a directory")
                included.add(path)
                if name == "E0CoreHarness" and path not in headers:
                    headers.append(path)
        required_includes = {upstream / "src", generated_headers}
        if name in {"E0CoreHarness", "E0LinkProbe"}:
            required_includes.add(harness)
        if not required_includes.issubset(included):
            raise ValueError(f"Actual compile groups omit required facade/core header directories: {name}")
        evidence[name] = {"id": target["id"], "artifact": str(artifact),
                          "source_hashes": {str(path): digest(path) for path in source_paths if path.is_file()},
                          "required_header_hashes": {str(path): digest(path) for path in required_headers},
                          "compile_groups": groups, "omitted_nonexistent_include_paths": omitted}
    if harness not in headers:
        raise ValueError("Actual facade compile groups omit its public include directory")
    return headers, evidence


def _library_stem(name):
    match = re.fullmatch(r"lib(.+?)\.(?:dylib|tbd)", name)
    return None if not match else re.sub(r"\.(?:[AB]|\d+(?:\.\d+)*)$", "", match[1])


def _sdk_dynamic(path, sdk, platform):
    path = inside(path, [sdk], "SDK dynamic/framework dependency")
    parts = path.relative_to(sdk).parts
    allowed = SDK_FRAMEWORKS | (DESKTOP_FRAMEWORKS if platform == "macos" else set())
    if parts[:2] == ("usr", "lib") and _library_stem(path.name) in SDK_LIBRARIES:
        return
    if parts[:3] == ("System", "Library", "Frameworks") and len(parts) >= 4 and parts[3].endswith(".framework") and parts[3][:-10] in allowed:
        return
    raise ValueError(f"Dynamic/framework dependency outside explicit SDK allowlist: {path}")


def _load_install_name(name, sdk, platform):
    if ".." in Path(name).parts:
        raise ValueError("Dylib install name contains parent traversal")
    allowed = SDK_FRAMEWORKS | (DESKTOP_FRAMEWORKS if platform == "macos" else set())
    if name.startswith("/usr/lib/") and "/" not in name[len("/usr/lib/"):] and _library_stem(Path(name).name) in SDK_LIBRARIES:
        stem = _library_stem(Path(name).name)
        if any(_library_stem(item.name) == stem for item in (sdk / "usr/lib").glob("lib" + stem + "*.tbd")):
            return
    if name.startswith("/System/Library/Frameworks/"):
        parts = name[len("/System/Library/Frameworks/"):].split("/")
        if parts[0].endswith(".framework") and parts[0][:-10] in allowed and parts[-1] == parts[0][:-10] and len(parts) in {2, 4} and (sdk / "System/Library/Frameworks" / parts[0]).is_dir():
            return
    raise ValueError(f"Non-SDK/unsupported final dylib install name: {name}")


def _link_contract(probe, build, prefix, sdk, platform, deployment):
    fragments = probe.get("link", {}).get("commandFragments")
    if not isinstance(fragments, list) or not fragments:
        raise ValueError("Complete link command fragments required")
    libraries, options = [], []
    for item in fragments:
        role = item.get("role")
        if role in {"libraries", "libraryPath", "frameworkPath"}:
            libraries.extend(shlex.split(item["fragment"]))
        elif role == "flags":
            options.extend(shlex.split(item["fragment"]))
        else:
            raise ValueError(f"Unknown link fragment role: {role}")
    if any("flto" in flag or "dead_strip" in flag for flag in options):
        raise ValueError("LTO/dead stripping cannot qualify the complete probe")
    # Apple's Clang CMake wrapper emits LINKER operands as repeated -Xlinker
    # pairs; normalize those exact driver arguments before validating options.
    forwarded = []
    index = 0
    while index < len(options):
        if options[index] == "-Xlinker":
            index += 1
            if index == len(options):
                raise ValueError("Missing -Xlinker operand")
        forwarded.append(options[index])
        index += 1
    options = forwarded
    search, flags, archives, frameworks = [], [], [], []
    # Search paths may occur after a -l operand; ld treats the complete -L list as
    # the search context. Resolve all of them first, preserving their order.
    i = 0
    while i < len(libraries):
        flag = libraries[i]
        if flag in {"-L", "-F"} or flag.startswith(("-L", "-F")):
            kind = flag[:2]
            if flag in {"-L", "-F"}:
                i += 1
                if i == len(libraries):
                    raise ValueError("Missing search-path operand")
                raw = libraries[i]
            else:
                raw = flag[2:]
            path = inside(build / raw, [build, prefix, sdk], "Link search path")
            if not path.is_dir() or (kind == "-F" and not path.is_relative_to(sdk)):
                raise ValueError("Invalid/non-SDK framework search path")
            if kind == "-L":
                search.append(path)
        i += 1
    i = 0
    while i < len(libraries):
        flag = libraries[i]
        if flag in {"-L", "-F"} or flag.startswith(("-L", "-F")):
            kind = flag[:2]
            if flag in {"-L", "-F"}:
                i += 1
                raw = libraries[i]
            else:
                raw = flag[2:]
            flags.append(kind + str((build / raw).resolve(strict=True)))
        elif flag in {"-framework", "-weak_framework"}:
            i += 1
            if i == len(libraries):
                raise ValueError("Missing framework operand")
            name = libraries[i]
            _sdk_dynamic(sdk / "System/Library/Frameworks" / (name + ".framework"), sdk, platform)
            frameworks.append(name)
            flags.extend([flag, name])
        elif flag.startswith("-l"):
            name = flag[2:]
            if not re.fullmatch(r"[A-Za-z0-9_+.-]+", name):
                raise ValueError("Unsupported -l operand")
            found = None
            for directory in search + [sdk / "usr/lib"]:
                exists = [directory / ("lib" + name + suffix) for suffix in [".dylib", ".tbd", ".a"] if (directory / ("lib" + name + suffix)).is_file()]
                if len(exists) > 1:
                    raise ValueError(f"Ambiguous static/dynamic -l resolution: {name}")
                if exists:
                    found = exists[0].resolve(strict=True)
                    break
            if found is None:
                raise ValueError(f"Unresolved -l operand: {name}")
            if found.suffix == ".a":
                inside(found, [build, prefix], "Static -l operand")
                archives.append(found)
            else:
                _sdk_dynamic(found, sdk, platform)
            flags.append(str(found))
        elif flag.endswith(".a"):
            path = inside(build / flag, [build, prefix], "Static library")
            archives.append(path)
            flags.append(str(path))
        elif flag.endswith((".dylib", ".tbd", ".framework")):
            path = (build / flag).resolve(strict=True)
            _sdk_dynamic(path, sdk, platform)
            flags.append(str(path))
        else:
            raise ValueError(f"Unsupported/unaudited library operand: {flag}")
        i += 1
    i = 0
    while i < len(options):
        flag = options[i]
        if flag.startswith("-Wl,-force_load,") or flag == "-force_load":
            if flag == "-force_load":
                i += 1
                if i == len(options):
                    raise ValueError("Missing force-load archive operand")
                raw = options[i]
            else:
                raw = flag[len("-Wl,-force_load,"):]
            path = inside(build / raw, [build, prefix], "Force-load archive")
            if path.suffix != ".a" or "," in str(path):
                raise ValueError("Unsupported force-load operand")
            archives.append(path)
            flags.append("-Wl,-force_load," + str(path))
        elif flag in {"-all_load", "-headerpad_max_install_names", "-search_paths_first", "-no_warn_duplicate_libraries"}:
            flags.append("-Wl," + flag)
        elif flag in {"-ObjC", "-Wl,-all_load", "-Wl,-headerpad_max_install_names", "-Wl,-search_paths_first", "-Wl,-no_warn_duplicate_libraries"}:
            flags.append(flag)
        elif flag in {"-arch", "-isysroot"}:
            i += 1
            if i == len(options) or (flag == "-arch" and options[i] != "arm64") or (flag == "-isysroot" and Path(options[i]).resolve(strict=True) != sdk):
                raise ValueError("Link architecture/SDK flag differs from contract")
        elif flag.startswith(("-miphoneos-version-min=", "-mios-simulator-version-min=", "-mmacosx-version-min=")):
            if version(flag.split("=", 1)[1]) != deployment:
                raise ValueError("Link deployment flag differs from contract")
        elif flag.startswith(("-O", "-g", "-D", "-Wno-")) or flag in {"-fsigned-char", "-fexceptions", "-frtti", "-fPIC", "-fPIE", "-stdlib=libc++"}:
            pass
        else:
            raise ValueError(f"Link option needs explicit review: {flag}")
        i += 1
    if not archives:
        raise ValueError("Static computational closure missing")
    # File API records explicit operands and omits the CXX driver's implicit
    # standard library. Make that runtime explicit for the Swift/ObjC++ app link.
    if not any(_library_stem(Path(flag).name) == "c++" for flag in flags):
        runtime = sdk / "usr/lib/libc++.tbd"
        _sdk_dynamic(runtime, sdk, platform)
        flags.append(str(runtime.resolve(strict=True)))
    return flags, list(dict.fromkeys(archives)), frameworks


def _sdk_zero_provenance(proof_path, audited, build, prefix, sdk, platform, deployment):
    unknown = [item for item in audited if item["sdk_unrecorded_members"]]
    if not unknown:
        return {"required": False, "sdk_unrecorded_member_count": 0}
    if proof_path is None:
        raise ValueError("SDK-field-0 assembly members require hash-bound compiler provenance")
    proof_path = proof_path.resolve(strict=True)
    proof = read_json(proof_path)
    expected = {"schema_version": 1, "evidence_kind": "reviewed_compiler_commands_for_sdk_unrecorded_members",
                "source_commit": PIN, "platform": platform, "deployment": ".".join(map(str, deployment[:2])),
                "sdk_settings_sha256": digest(sdk / "SDKSettings.json")}
    for key, value in expected.items():
        if proof.get(key) != value:
            raise ValueError(f"SDK-zero provenance contract mismatch: {key}")
    if Path(proof.get("prefix", "")).resolve(strict=True) != prefix or Path(proof.get("sdk_path", "")).resolve(strict=True) != sdk:
        raise ValueError("SDK-zero provenance prefix/SDK differs from export contract")
    entries = {}
    for item in proof.get("archives", []):
        path = inside(Path(item["path"]), [prefix], "SDK-zero provenance archive")
        if path in entries:
            # Installed libpng.a -> libpng16.a aliases refer to one byte-identical
            # archive. Coalesce only hash/count-identical alias records.
            previous = entries[path]
            if (previous.get("sha256"), previous.get("sdk_zero_member_count")) != (item.get("sha256"), item.get("sdk_zero_member_count")):
                raise ValueError("Conflicting SDK-zero provenance aliases")
            previous["commands"] = previous.get("commands", []) + item.get("commands", [])
        else:
            entries[path] = dict(item)
    bindings = []
    for archive in unknown:
        path = Path(archive["path"])
        item = entries.get(path)
        if item is None or item.get("sha256") != archive["sha256"] or item.get("sdk_zero_member_count") != len(archive["sdk_unrecorded_members"]):
            raise ValueError("SDK-zero provenance archive hash/member count differs")
        arguments, evidence = [], []
        for command in item.get("commands", []):
            source = inside(Path(command["evidence_path"]), [proof_path.parent, build, prefix], "Compiler provenance evidence")
            if digest(source) != command.get("evidence_sha256"):
                raise ValueError("Compiler provenance evidence hash mismatch")
            text = command.get("command_text", "")
            if not text or len(text) > 65536 or text not in source.read_text(errors="strict"):
                raise ValueError("Compiler provenance text is absent from referenced evidence")
            argv = command.get("arguments", [])
            normalized_text = " ".join(shlex.split(text.replace("\\\n", " ")))
            if not argv or any(not isinstance(arg, str) or not arg or arg not in normalized_text for arg in argv):
                raise ValueError("Compiler provenance argv is not bound to observed text")
            arguments.extend(argv)
            evidence.append({"path": str(source), "sha256": command["evidence_sha256"]})
        def paired(key):
            return [arguments[index + 1] for index, arg in enumerate(arguments[:-1]) if arg == key]
        targets = paired("-target") + paired("--target") + [arg.split("=", 1)[1] for arg in arguments if arg.startswith("--target=")]
        if not ("arm64" in paired("-arch") or any(value.startswith("arm64-apple-") for value in targets)):
            raise ValueError("Compiler provenance does not establish ARM64")
        minimum_flags = [arg.split("=", 1)[1] for arg in arguments if arg.startswith(("-miphoneos-version-min=", "-mios-simulator-version-min=", "-mmacosx-version-min="))]
        target_versions = [match[1] for value in targets if (match := re.search(r"-apple-(?:ios|macosx)(\d+(?:\.\d+)*)", value))]
        if not any(version(value) == deployment for value in minimum_flags + target_versions):
            raise ValueError("Compiler provenance does not establish configured deployment")
        if platform == "device" and any("simulator" in target for target in targets):
            raise ValueError("Device compiler provenance names simulator target")
        sdk_flags = paired("-isysroot") + paired("--sysroot") + [arg.split("=", 1)[1] for arg in arguments if arg.startswith("--sysroot=")]
        sdk_environment = [arg.split("=", 1)[1] for arg in arguments if arg.startswith("SDKROOT=")]
        if not any(Path(value).resolve(strict=True) == sdk for value in sdk_flags):
            # GMP's authentic xcrun wrapper selects SDK through SDKROOT plus
            # --sdk. Do not invent an unobserved -isysroot compiler argument.
            if SDK_NAMES[platform] not in paired("--sdk") or not any(Path(value).resolve(strict=True) == sdk for value in sdk_environment):
                raise ValueError("Compiler provenance does not establish selected SDK")
            current = Path(subprocess.check_output(["xcrun", "--sdk", SDK_NAMES[platform], "--show-sdk-path"], text=True).strip()).resolve(strict=True)
            if current != sdk:
                raise ValueError("Current xcrun SDK differs from hash-bound GMP SDKROOT")
        bindings.append({"archive": str(path), "sha256": archive["sha256"],
                         "sdk_unrecorded_members": archive["sdk_unrecorded_members"],
                         "compiler_evidence": evidence})
    return {"required": True, "path": str(proof_path), "sha256": digest(proof_path),
            "sdk_unrecorded_member_count": sum(len(item["sdk_unrecorded_members"]) for item in unknown),
            "bindings": bindings, "limitation": "Mach-O SDK field remains 0/unrecorded; compiler provenance establishes selected SDK separately."}


def xcquote(value):
    if any(char in value for char in "\r\n$"):
        raise ValueError("Unexpected build-setting interpolation")
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _atomic_write(path, content):
    descriptor, temporary = tempfile.mkstemp(prefix=path.name + ".", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w") as stream:
            stream.write(content)
        os.replace(temporary, path)
    finally:
        if Path(temporary).exists():
            Path(temporary).unlink()


def _invalidate(build):
    if not build.is_dir():
        raise ValueError("Build directory does not exist")
    history = build / "CoreLink-history"
    for name in ["CoreLink.xcconfig", "CoreLink.json"]:
        previous = build / name
        if previous.is_file():
            history.mkdir(exist_ok=True)
            destination = history / (digest(previous) + "-" + name)
            if not destination.exists():
                destination.write_bytes(previous.read_bytes())
    _atomic_write(build / "CoreLink.xcconfig", "// Current export is unqualified until all audits succeed.\nE0_CORE_LINKED = 0\n")
    _atomic_write(build / "CoreLink.json", json.dumps({"status": "audit_pending_or_failed", "qualified_link": False}) + "\n")


def export(build: Path, prefix: Path, platform: str, upstream: Path, harness: Path, sdk_zero_provenance: Path | None = None) -> dict:
    build = build.resolve(strict=True)
    _invalidate(build)  # Invalidate before other path/contract validation can fail.
    try:
        prefix, upstream, harness = [path.resolve(strict=True) for path in [prefix, upstream, harness]]
        contract = _contract(build, prefix, platform, upstream, harness)
        probe, targets = read_probe(build)
        sdk, deployment, expected = contract["sdk"], contract["deployment"], PLATFORMS[platform]
        headers, target_evidence = _validate_targets(probe, targets, build, prefix, sdk, upstream, harness, platform)
        artifact = _target_artifact(probe, build)
        with artifact.open("rb") as stream:
            info = _stream_macho(stream, 0, artifact.stat().st_size, artifact.name, expected, MH_EXECUTE, deployment)
        if tuple(info["minimum_os"]) != deployment:
            raise ValueError("Probe deployment differs from configured app deployment")
        selected_sdk_version = version(read_json(sdk / "SDKSettings.json")["Version"])
        if tuple(info["sdk"]) != selected_sdk_version:
            raise ValueError("Executable probe SDK differs from selected SDK")
        for name in info["dylibs"]:
            _load_install_name(name, sdk, platform)
        flags, archives, frameworks = _link_contract(probe, build, prefix, sdk, platform, deployment)
        required_archives = {_target_artifact(targets[name], build) for name in REQUIRED_TARGETS if name != "E0LinkProbe"}
        if not required_archives.issubset(set(archives)):
            raise ValueError("Link operands omit required core/harness artifacts")
        forced = {Path(flag[len("-Wl,-force_load,"):]) for flag in flags if flag.startswith("-Wl,-force_load,")}
        if not {_target_artifact(targets[name], build) for name in ["libslic3r", "libslic3r_cgal"]}.issubset(forced):
            raise ValueError("Probe does not force-link complete retained-core members")
        freshness = [contract["path"], *archives]
        freshness += [Path(path) for target in target_evidence.values() for path in target["source_hashes"]]
        freshness += [Path(path) for target in target_evidence.values() for path in target["required_header_hashes"]]
        if any(path.stat().st_mtime_ns > artifact.stat().st_mtime_ns for path in freshness):
            raise ValueError("Probe stale relative to configured sources/archives")
        audited = [_audit_archive(path, expected, deployment, selected_sdk_version) for path in archives]
        sdk_provenance = _sdk_zero_provenance(sdk_zero_provenance, audited, build, prefix, sdk, platform, deployment)
        result = {"generated_utc": dt.datetime.now(dt.timezone.utc).isoformat(), "qualified_link": True,
                  "platform": platform, "architecture": "arm64", "source_commit": PIN, "version": VERSION,
                  "link_probe": str(artifact), "link_probe_sha256": digest(artifact), "probe_macho": info,
                  "archives": audited, "frameworks": frameworks, "link_flags": flags,
                  "headers": [str(path) for path in headers], "targets": target_evidence,
                  "configure_contract": contract["values"], "configure_contract_sha256": contract["sha256"],
                  "sdk_settings_sha256": contract["sdk_settings_sha256"], "file_api_hashes": probe["_e0_reply_hashes"],
                  "sdk_unrecorded_provenance": sdk_provenance,
                  "local_slice_executed": False,
                  "limits": ["Metadata/link audit only; no functional slicing, semantic equality, memory fit or device execution proof."]}
        _atomic_write(build / "CoreLink.json", json.dumps(result, indent=2) + "\n")
        config = ["// Generated after ARM64 executable, archive, target graph and build-contract audit.",
                  "E0_CORE_LINKED = 1", "E0_UPSTREAM_VERSION = " + VERSION, "E0_CORE_PLATFORM = " + platform,
                  "CLANG_CXX_LANGUAGE_STANDARD = c++17",
                  "HEADER_SEARCH_PATHS = $(inherited) " + " ".join(xcquote(str(path)) for path in headers),
                  "E0_CORE_LDFLAGS = " + " ".join(map(xcquote, flags))]
        _atomic_write(build / "CoreLink.xcconfig", "\n".join(config) + "\n")  # Commit marker last.
        return result
    except Exception as error:
        _atomic_write(build / "CoreLink.failure.json", json.dumps({"qualified_link": False, "error": str(error)}, indent=2) + "\n")
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", required=True, type=Path)
    parser.add_argument("--prefix", required=True, type=Path)
    parser.add_argument("--platform", choices=PLATFORMS, required=True)
    parser.add_argument("--upstream", required=True, type=Path)
    parser.add_argument("--harness", type=Path, default=Path(__file__).resolve().parents[1] / "harness-291")
    parser.add_argument("--sdk-zero-provenance", type=Path, help="Reviewed archive/hash-bound compiler evidence for assembly members with SDK field 0")
    args = parser.parse_args()
    try:
        result = export(args.build, args.prefix, args.platform, args.upstream, args.harness, args.sdk_zero_provenance)
    except (ValueError, OSError, KeyError, TypeError, IndexError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Core export failed: {error}\n")
    print(json.dumps({"platform": result["platform"], "archives": len(result["archives"]),
                      "audited_members": sum(item["members"] for item in result["archives"]),
                      "xcconfig": str(args.build / "CoreLink.xcconfig")}, indent=2))


if __name__ == "__main__":
    main()
