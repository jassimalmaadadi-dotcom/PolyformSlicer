#!/usr/bin/env python3
"""Check release metadata, notice hashes and the public documentation link graph."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from urllib.parse import unquote, urlsplit

from public_source import SourceError, parse_manifest

ROOT = Path(__file__).resolve().parents[2]


def normalized_name(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def locked_versions(path):
    locks = {}
    for line in path.read_text().splitlines():
        line = line.partition("#")[0].strip()
        if line:
            name, version = line.split()[0].split("==")
            key = normalized_name(name)
            if key in locks:
                raise ValueError("Duplicate package in lock")
            locks[key] = version
    return locks


def validate(root):
    errors = []
    version = (root / "VERSION").read_text(encoding="ascii").strip()
    if not re.fullmatch(r"(\d+)\.(\d+)\.(\d+)-beta", version):
        return ["VERSION is not a beta semantic version"]
    info = plistlib.loads((root / "Studio/Info.plist").read_bytes())
    spec = (root / "Studio/project.yml").read_text()
    for key in ("CFBundleShortVersionString", "StudioReleaseVersion"):
        if (info.get(key) != "$(MARKETING_VERSION)"
                or not re.search(r"^\s*" + key + r":\s*\$\(MARKETING_VERSION\)\s*$", spec, re.M)):
            errors.append(f"{key} must use the Apple target marketing version")
    if info.get("CFBundleDisplayName") != "Polyform Slicer":
        errors.append("The Apple app display name must be Polyform Slicer")
    if not re.search(r"^\s*CFBundleDisplayName:\s*Polyform Slicer\s*$", spec, re.M):
        errors.append("XcodeGen would change the Polyform Slicer display name")
    if info.get("CFBundleVersion") != "$(CURRENT_PROJECT_VERSION)":
        errors.append("Apple build number is not supplied by the target")

    inventory = json.loads((root / "docs/release/dependencies.json").read_text())
    for platform, lock in (
        ("macOS", "controller/requirements-macos-runtime.txt"),
        ("Windows", "controller/windows/requirements.txt"),
    ):
        packaged = {normalized_name(p["name"]): p["version"] for p in inventory["python_runtime_packages"]
                    if platform in p["platforms"]}
        if packaged != locked_versions(root / lock):
            errors.append(f"{platform} packaged Python inventory and build lock disagree")
    for tool in inventory.get("development_toolchains", []):
        lock = (root / tool["lock"]).read_bytes()
        manifest = json.loads((root / tool["manifest"]).read_text())
        locked = json.loads(lock)
        if manifest["version"] != version or locked["version"] != version:
            errors.append(f"{tool['name']} and release version disagree")
        if hashlib.sha256(lock).hexdigest() != tool["lock_sha256"]:
            errors.append(f"{tool['name']} lock differs from the audited inventory")
    for component in [*inventory["native_components"], *inventory["package_notices"]]:
        for item in component["notices"]:
            dest = (root / item["path"]).resolve()
            if not dest.is_relative_to(root / "licenses") or not dest.is_file():
                errors.append(f"Missing or invalid notice for {component['name']}")
            elif hashlib.sha256(dest.read_bytes()).hexdigest() != item["sha256"]:
                errors.append(f"Changed notice for {component['name']}")
    app = root / "Studio/Studio.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    mac = root / "controller/printer-link/Package.resolved"
    def swift_pins(path):
        return {p["identity"]: (p["state"]["version"], p["state"]["revision"])
                for p in json.loads(path.read_text())["pins"]}
    if swift_pins(app) != swift_pins(mac):
        errors.append("Apple app and Mac Companion have inconsistent Swift pins")
    if swift_pins(app) != {x["name"]: (x["version"], x["revision"]) for x in inventory["swift_packages"]}:
        errors.append("Dependency inventory differs from the Swift lockfiles")
    marketing = re.search(r"^\s*MARKETING_VERSION: (\d+\.\d+\.\d+)\s*$", spec, re.M)
    build = re.search(r'''^\s*CURRENT_PROJECT_VERSION:\s*(["']?)(\d+(?:\.\d+)*)\1\s*$''', spec, re.M)
    notes = (root / "docs/release/RELEASE_NOTES.md").read_text()
    if not marketing or not build:
        errors.append("Apple release version and build must be numeric")
    else:
        tag = f"v{marketing[1]}-beta.{build[2].replace('.', '')}"
        if f"Release tag `{tag}`" not in notes:
            errors.append("Release notes do not name the current Apple build tag")
        source_url = (f"https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/{tag}/"
                      f"Polyform-Slicer-iOS-{marketing[1]}-{build[2]}-source.tar.gz")
        about = (root / "Studio/Sources/StudioAppSettings.swift").read_text()
        if source_url not in notes or f'URL(string: "{source_url}")' not in about:
            errors.append("The Apple license screen and release notes must link to the matching source archive")
    entries = parse_manifest((root / "scripts/release/public-source-manifest.tsv").read_bytes())
    selected = {root / entry.path for entry in entries}
    public_paths = selected | {parent for path in selected for parent in path.parents if parent.is_relative_to(root)}
    docs = sorted(path for path in selected if path.suffix == ".md" and not path.is_relative_to(root / "licenses"))
    for doc in docs:
        for match in re.finditer(r"\]\((<[^>]+>|[^)\s]+)\)", doc.read_text()):
            target = match.group(1).strip("<>")
            url = urlsplit(target)
            if url.scheme or not url.path:
                continue
            local = (doc.parent / unquote(url.path)).resolve()
            if local not in public_paths or not local.exists():
                errors.append(f"Invalid local link in {doc.name}: {target}")
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--app-bundle", type=Path, help="Also verify the staged P3C profile overlay in the app")
    args = parser.parse_args()
    root = args.root.resolve()
    try:
        errors = validate(root)
    except (OSError, ValueError, KeyError, SourceError, plistlib.InvalidFileException) as exc:
        errors = [f"Cannot validate release inputs ({type(exc).__name__})"]
    if args.app_bundle is not None:
        try:
            subprocess.run([sys.executable, "-B", root / "scripts/stage-resources.py",
                            "--check-app", args.app_bundle], check=True)
        except (OSError, subprocess.CalledProcessError):
            errors.append("Cannot verify the staged P3C profile overlay")
        try:
            subprocess.run([sys.executable, "-B", root / "scripts/release/stage_usage_privacy.py",
                            "--check-app", args.app_bundle], check=True)
        except (OSError, subprocess.CalledProcessError):
            errors.append("Cannot verify sharing mode and bundled privacy declarations")
    for error in errors:
        print(error)
    if not errors:
        print("Release metadata, runtime locks, native notices and public documentation links agree.")
    return int(bool(errors))


if __name__ == "__main__":
    raise SystemExit(main())
