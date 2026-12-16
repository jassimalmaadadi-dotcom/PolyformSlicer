"""Pinned upstream inputs shared by the native build and resource tools."""
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile

REPO = Path(__file__).resolve().parents[1]
BUILD = REPO / "build" / "native"
OPENSSL_VERSION = "3.5.9"
OPENSSL_ARCHIVE_SHA256 = "603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a"
UPSTREAM_URL = "https://github.com/bambulab/BambuStudio.git"
UPSTREAM_COMMIT = "56a57d00a591360cf41bf21383915ee5bf357be5"
P3C_PROFILES_COMMIT = "7aff212e8ab491fb29065973e65de5e5fe0918b8"
P3C_PROFILE_PATHS = (
    "/version.inc",
    "/deps/OpenMeshCraft/",
    "/LICENSE",
    "/resources/profiles/BBL.json",
    "/resources/profiles/BBL/machine/*.json",
    "/resources/profiles/BBL/process/*.json",
    "/resources/profiles/BBL/filament/*.json",
    "/resources/profiles/BBL/Bambu Lab P3C_cover.png",
    "/resources/printers/N11.json",
)

def upstream_source():
    return Path(os.environ.get("STUDIO_UPSTREAM_SOURCE", BUILD / "upstream")).resolve()

def p3c_profile_source(build=BUILD):
    return Path(os.environ.get("STUDIO_P3C_PROFILE_SOURCE", build / "p3c-profiles")).resolve()

def verify_p3c_profile_source(source):
    if not (source / "version.inc").is_file():
        raise SystemExit("Run scripts/native-build.py fetch-profiles or set STUDIO_P3C_PROFILE_SOURCE to the pinned P3C profile checkout.")
    verify_upstream(source, P3C_PROFILES_COMMIT)

def verify_upstream(source, revision=UPSTREAM_COMMIT):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(source), *args], text=True).strip()
    if not (source / "version.inc").is_file():
        raise SystemExit("Run scripts/native-build.py fetch or set STUDIO_UPSTREAM_SOURCE to the pinned upstream checkout.")
    if git("rev-parse", "--show-toplevel") != str(source) or git("rev-parse", "HEAD") != revision:
        raise SystemExit("Native resources require the pinned Bambu Studio revision.")
    if git("status", "--porcelain", "--untracked-files=no"):
        raise SystemExit("Native resources require unchanged, tracked upstream files.")

def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


# Several patches touch the same file. Check the whole ordered stack and
# resulting source, including headers, instead of checking an intermediate.
PATCH_MANIFEST = REPO / "core/patches/verified.json"


def reviewed_stack():
    manifest = json.loads(PATCH_MANIFEST.read_text())
    paths = [REPO / "core/native-build/patches/core-platform.patch",
             *sorted((REPO / "core/patches").glob("*.patch"))]
    expected = [{"path": p.relative_to(REPO).as_posix(), "sha256": sha256(p)} for p in paths]
    if manifest["revision"] != UPSTREAM_COMMIT or expected != manifest["patches"]:
        raise ValueError("Native patch list, order or contents differ from the reviewed stack")
    return paths, manifest["files"]


def reviewed_overlays(source):
    paths, files = reviewed_stack()
    git = ["git", "-C", str(source)]
    if subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip() != UPSTREAM_COMMIT:
        raise ValueError("Unexpected base revision for native patches")
    changed = subprocess.check_output([*git, "diff", "--name-only", "-z", "HEAD"], text=True)
    if set(changed.rstrip("\0").split("\0")) != set(files):
        raise ValueError("Native source has missing or unexpected changes")
    overlays = []
    for name, spec in files.items():
        final = source / name
        if final.is_symlink() or sha256(final) != spec["sha256"]:
            raise ValueError("Native source differs from reviewed result: " + name)
        for relative in spec["patches"]:
            patch = REPO / relative
            if patch not in paths:
                raise ValueError("Unreviewed patch in native manifest: " + relative)
            overlays.append({"path": str(final), "baseline_sha256": spec["before"],
                             "sha256": spec["sha256"], "patch": str(patch), "patch_sha256": sha256(patch)})
    return overlays


# The 2.9.2.65 recipe still downloads the same OpenMeshCraft source archive
# as the old dependency. The patched source and copied wrapper distinguish it.
OMC_RECEIPT = ".e0-openmeshcraft.json"
OMC_RECIPE_HASH = "2a51b617f51641df59d17eeeaa647fa73d68d607d01b1d9132733b06d5667489"
OMC_PATCHED_HASH = "7964357ca7cc4f9ae6db37ccadbdaed7eb3b44d2eeafbb60d707ff993e8459ef"
OMC_PLATFORMS = {"macos": "host-Darwin-arm64", "simulator": "ios-simulator-arm64", "device": "ios-device-arm64"}
OMC_HEADER = "include/OpenMeshCraft/OpenMeshCraftBoolean.h"
OMC_INSTALL = {
    "lib/libOpenMeshCraft.a": "src/OpenMeshCraft/libOpenMeshCraft.a",
    "lib/libOpenMeshCraftBoolean.a": "libOpenMeshCraftBoolean.a",
    "lib/libshewchuk_predicates.a": "external/shewchuk-predicates/libshewchuk_predicates.a",
    "lib/cmake/OpenMeshCraft/OpenMeshCraftConfig.cmake": "OpenMeshCraftConfig.cmake",
    OMC_HEADER: None,
}


def _omc_hashes(root, names):
    hashes = {}
    for name in names:
        path = root / name
        if not path.is_file() or path.resolve() != path:
            raise ValueError(f"Missing or indirect OpenMeshCraft file: {path}")
        hashes[name] = sha256(path)
    return hashes


def _omc_digest(hashes):
    return hashlib.sha256(json.dumps(hashes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def _omc_receipt(prefix, platform, recipes):
    marker = prefix / ".e0-platform"
    if not marker.is_file() or marker.read_text().strip() != OMC_PLATFORMS[platform]:
        raise ValueError("OpenMeshCraft prefix does not match the selected Apple platform")
    if _omc_digest(recipes) != OMC_RECIPE_HASH:
        raise ValueError("OpenMeshCraft requires the exact 2.9.2.65 recipe, patches and wrapper")
    files = _omc_hashes(prefix, OMC_INSTALL)
    if files[OMC_HEADER] != recipes["wrapper/OpenMeshCraftBoolean.h"]:
        raise ValueError("OpenMeshCraft installed header differs from the reviewed wrapper")
    return {"version": 1, "source_commit": P3C_PROFILES_COMMIT, "platform": platform,
            "recipe_sha256": recipes, "patched_sources_sha256": OMC_PATCHED_HASH, "installed_sha256": files}


def _archive_content(path):
    # CMake runs ranlib during installation. Only the 12-byte timestamp on
    # the initial symbol index may change. The receipt hashes the entire file.
    with path.open("rb") as stream:
        header = stream.read(80)
        if not header.startswith(b"!<arch>\n") or b"__.SYMDEF" not in header[68:]:
            raise ValueError(f"Unexpected OpenMeshCraft archive index: {path}")
        digest = hashlib.sha256(header[:24] + header[36:])
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.digest()


def record_omc(prefix, platform, source, build):
    """Issue an install receipt only for a matching, completed CMake build."""
    import runpy
    verify_p3c_profile_source(source)
    recipe = source / "deps/OpenMeshCraft"
    recipes = _omc_hashes(recipe, (p.relative_to(recipe).as_posix() for p in recipe.rglob("*") if p.is_file()))
    receipt = _omc_receipt(prefix, platform, recipes)
    cache = dict(re.findall(r"^([A-Z_]+):[^=\n]+=(.*)$", (build / "CMakeCache.txt").read_text(), re.M))
    built_source = Path(cache["CMAKE_HOME_DIRECTORY"]).resolve(strict=True)
    installed = Path(cache["CMAKE_INSTALL_PREFIX"]).resolve(strict=True)
    if (cache.get("CMAKE_PROJECT_NAME") != "OpenMeshCraft" or cache.get("CMAKE_BUILD_TYPE") != "Release"
            or cache.get("CMAKE_OSX_ARCHITECTURES") != "arm64"):
        raise ValueError("Expected an arm64 Release OpenMeshCraft build")
    copied = {"CMakeLists.txt": "CMakeLists.txt.in", "OpenMeshCraftConfig.cmake.in": "OpenMeshCraftConfig.cmake.in",
              "bambu_wrapper/OpenMeshCraftBoolean.h": "wrapper/OpenMeshCraftBoolean.h",
              "bambu_wrapper/OpenMeshCraftBoolean.cpp": "wrapper/OpenMeshCraftBoolean.cpp"}
    if _omc_hashes(built_source, copied) != {dst: recipes[src] for dst, src in copied.items()}:
        raise ValueError("OpenMeshCraft build uses a different wrapper or CMake template")
    patched = {path for patch in recipe.glob("*.patch")
               for path in re.findall(r"^diff --git a/(\S+) b/", patch.read_text(), re.M)}
    if _omc_digest(_omc_hashes(built_source, patched)) != OMC_PATCHED_HASH:
        raise ValueError("OpenMeshCraft build does not contain both reviewed patches")
    manifest = set((build / "install_manifest.txt").read_text().splitlines())
    if manifest != {str(installed / name) for name in OMC_INSTALL} or _omc_hashes(installed, OMC_INSTALL) != receipt["installed_sha256"]:
        raise ValueError("OpenMeshCraft prefix does not match the original CMake installation")
    audit = runpy.run_path(str(REPO / "core/native-build/tools/export_core.py"))
    for name, output in OMC_INSTALL.items():
        if name.endswith(".a"):
            audit["audit_archive"](prefix / name, audit["PLATFORMS"][platform])
            if _archive_content(build / output) != _archive_content(prefix / name):
                raise ValueError("Installed OpenMeshCraft archive differs from build: " + name)
        elif output and sha256(build / output) != receipt["installed_sha256"][name]:
            raise ValueError("Installed OpenMeshCraft package config differs from build")
    with tempfile.NamedTemporaryFile("w", dir=prefix, delete=False) as stream:
        json.dump(receipt, stream, indent=2, sort_keys=True)
        stream.write("\n")
    os.replace(stream.name, prefix / OMC_RECEIPT)


def verify_omc(prefix, platform, archives=None):
    """Recheck the full installed bytes, including the header and package config."""
    prefix = prefix.resolve(strict=True)
    path = prefix / OMC_RECEIPT
    if path.is_symlink() or not path.is_file():
        raise ValueError("Missing OpenMeshCraft 2.9.2.65 install receipt. Build the platform dependencies first.")
    receipt = json.loads(path.read_text())
    if receipt != _omc_receipt(prefix, platform, receipt.get("recipe_sha256")):
        raise ValueError("OpenMeshCraft platform or installed files changed since qualification")
    if archives is not None:
        expected = {prefix / name for name in OMC_INSTALL if name.endswith(".a")}
        names = {p.name for p in expected}
        if {Path(p) for p in archives if Path(p).name in names} != expected:
            raise ValueError("Link graph must use all three OpenMeshCraft archives from the qualified prefix")
    return {"prefix": str(prefix), "receipt_sha256": sha256(path)}


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description="Qualify installed OpenMeshCraft against its original build")
    parser.add_argument("--record-omc", action="store_true", required=True)
    parser.add_argument("--platform", choices=[*OMC_PLATFORMS, *OMC_PLATFORMS.values()], required=True)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--omc-source", type=Path, required=True)
    parser.add_argument("--omc-build", type=Path, required=True)
    args = parser.parse_args()
    platform = {v: k for k, v in OMC_PLATFORMS.items()}.get(args.platform, args.platform)
    record_omc(args.prefix.resolve(strict=True), platform, args.omc_source.resolve(strict=True), args.omc_build.resolve(strict=True))
    print(json.dumps(verify_omc(args.prefix, platform)))
