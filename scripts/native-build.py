#!/usr/bin/env python3
"""Build the native CPU dependencies, Studio core and unsigned iOS app."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import signal
import shutil
import subprocess
import sys
import tempfile

from native_inputs import (
    BUILD, P3C_PROFILE_PATHS, P3C_PROFILES_COMMIT, REPO, UPSTREAM_COMMIT, UPSTREAM_URL,
    p3c_profile_source, upstream_source, verify_p3c_profile_source, verify_upstream, reviewed_stack, reviewed_overlays, verify_omc,
)

RECIPES = REPO / "core/native-build"
DEPENDENCY_RECIPES_COMMIT = "47a13eeb1d9af65ef2371e361c856e21d4f6ca72"
SDK = {"macos": "macosx", "device": "iphoneos", "simulator": "iphonesimulator"}
TOOLCHAIN = {"macos": "macos-arm64.cmake", "device": "ios-device.cmake", "simulator": "ios-simulator.cmake"}


def command(*args, cwd=REPO, timeout=2700):
    def interrupt(_signal, _frame):
        raise KeyboardInterrupt

    former_sigterm = signal.signal(signal.SIGTERM, interrupt)
    try:
        with subprocess.Popen([str(arg) for arg in args], cwd=cwd, start_new_session=True) as process:
            try:
                code = process.wait(timeout)
            except (subprocess.TimeoutExpired, KeyboardInterrupt):
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
                except ProcessLookupError:
                    pass
                raise
            if code:
                raise subprocess.CalledProcessError(code, args)
    finally:
        signal.signal(signal.SIGTERM, former_sigterm)


def tree_at_revision(path, url, revision, sparse_paths=()):
    if path.exists():
        result = subprocess.check_output(["git", "-C", str(path), "rev-parse", "HEAD"], text=True)
        if result.strip() != revision:
            raise SystemExit(f"Expected pinned revision at {path}")
        sparse = subprocess.run(["git", "-C", str(path), "config", "--bool", "--get", "core.sparseCheckout"],
                                capture_output=True, text=True, check=False)
        if sparse_paths and sparse.stdout.strip() == "true":
            verify_upstream(path, revision)
            command("git", "-C", path, "sparse-checkout", "set", "--no-cone", *sparse_paths)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="studio-source-", dir=path.parent) as workspace:
        target = Path(workspace) / "source"
        command("git", "init", "--quiet", target)
        if sparse_paths:
            command("git", "-C", target, "remote", "add", "origin", url)
            command("git", "-C", target, "config", "remote.origin.promisor", "true")
            command("git", "-C", target, "config", "remote.origin.partialclonefilter", "blob:none")
            command("git", "-C", target, "fetch", "--filter=blob:none", "--no-tags", "--depth=1", "origin", revision,
                    timeout=600)
            command("git", "-C", target, "sparse-checkout", "set", "--no-cone", *sparse_paths)
        else:
            command("git", "-C", target, "fetch", "--no-tags", "--depth=1", url, revision, timeout=600)
        command("git", "-C", target, "checkout", "--quiet", "--detach", "FETCH_HEAD")
        result = subprocess.check_output(["git", "-C", str(target), "rev-parse", "HEAD"], text=True)
        if result.strip() != revision:
            raise SystemExit("Fetched upstream did not match the requested revision.")
        target.rename(path)


def patched_tree(root, upstream):
    # Always apply the exact tracked patches to a fresh target checkout. The
    # public resource checkout is independent and remains unchanged.
    patches, _ = reviewed_stack()
    target = root / "patched-upstream"
    expected = b"".join(path.read_bytes() for path in patches)
    fingerprint = hashlib.sha256(expected).hexdigest()
    marker = root / "patched-upstream.sha256"
    def tracked_digest(path):
        delta = subprocess.check_output(["git", "-C", str(path), "diff", "--binary", "HEAD"])
        return hashlib.sha256(delta).hexdigest()
    if target.exists():
        if not marker.is_file() or marker.read_text().splitlines() != [fingerprint, tracked_digest(target)]:
            raise SystemExit("Patched source already exists with a different build contract. Use a fresh --build-directory.")
        reviewed_overlays(target)
        return target
    with tempfile.TemporaryDirectory(prefix="studio-patched-", dir=root) as workspace:
        pristine = Path(workspace) / "checkout"
        tree_at_revision(pristine, upstream, UPSTREAM_COMMIT)
        for patch in patches:
            command("git", "-C", pristine, "apply", "--check", patch)
            command("git", "-C", pristine, "apply", patch)
        reviewed_overlays(pristine)
        pristine.rename(target)
    marker.write_text(f"{fingerprint}\n{tracked_digest(target)}\n")
    return target


@contextmanager
def build_lock(root):
    root.mkdir(parents=True, exist_ok=True)
    with (root / ".lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Another native build owns this build directory.")
        yield


def strip_release_debug_map(derived, sdk):
    # Xcode has already created the local dSYM. The unsigned app can
    # still contain a debug map with absolute object-file paths.
    app = derived / "Build/Products" / f"Release-{sdk}" / "Studio.app"
    executable = app / "Studio"
    if not executable.is_file() or executable.is_symlink() or not executable.resolve().is_relative_to(derived):
        raise RuntimeError("The expected unsigned Release executable is missing from the build outputs.")
    if (app / "_CodeSignature").exists() or (app / "embedded.mobileprovision").exists():
        raise RuntimeError("The Release app already has a bundle signature or provisioning profile.")
    description = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=4", str(executable)],
                                 capture_output=True, text=True, timeout=30,
                                 env={**os.environ, "LC_ALL": "C"})
    fields = description.stderr.splitlines()
    if description.returncode == 0:
        unsigned = "Signature=adhoc" in fields and not any(line.startswith("Authority=") for line in fields)
    else:
        unsigned = any(line.endswith(": code object is not signed at all") for line in fields)
    if not unsigned:
        raise RuntimeError("The Release executable could not be verified as unsigned or linker ad hoc.")
    command("xcrun", "--sdk", sdk, "strip", "-S", "-T", executable)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("fetch", "fetch-profiles", "configure-deps", "deps", "configure-core", "core", "export", "app"))
    parser.add_argument("--platform", choices=SDK, default="simulator")
    parser.add_argument("--configuration", choices=("Debug", "Release"), default="Release")
    parser.add_argument("--build-directory", type=Path, default=BUILD)
    parser.add_argument("--jobs", choices=(1, 2), default=2, type=int)
    parser.add_argument("--target", action="append")
    parser.add_argument("--sdk-zero-provenance", type=Path)
    parser.add_argument("--overlay", type=Path, help="Explicit generated runtime overlay .xcconfig for the app")
    parser.add_argument("--build-for-testing", action="store_true", help="Build offline app test bundles without running them")
    options = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        parser.error("Native builds require an Apple silicon Mac with Xcode.")
    root = options.build_directory.resolve()
    upstream = upstream_source() if "STUDIO_UPSTREAM_SOURCE" in os.environ else root / "upstream"
    profiles = p3c_profile_source(root)
    action = options.action
    if action in ("export", "app") and options.platform == "macos":
        parser.error(f"{action} is available for device and simulator.")
    selected = options.platform
    prefix = root / f"prefix-{selected}"
    platform_build = root / f"core-{selected}"
    deps_build = root / f"deps-{selected}"
    ninja = shutil.which("ninja")
    if action in ("configure-deps", "deps", "configure-core", "core") and not ninja:
        parser.error("Install Ninja and put its executable on PATH.")
    common = ["-G", "Ninja", f"-DCMAKE_MAKE_PROGRAM:FILEPATH={ninja}", f"-DCMAKE_TOOLCHAIN_FILE={RECIPES / 'cmake' / TOOLCHAIN[selected]}",
              "-DCMAKE_BUILD_TYPE=Release", f"-DE0_PREFIX={prefix}", f"-DE0_TARGET_PREFIX={prefix}",
              f"-DCMAKE_PROJECT_TOP_LEVEL_INCLUDES:FILEPATH={RECIPES / 'cmake/release-paths.cmake'}",
              f"-DE0_RELEASE_SOURCE_ROOT:PATH={REPO.resolve()}", f"-DE0_RELEASE_BUILD_ROOT:PATH={root}",
              "-DCMAKE_POLICY_VERSION_MINIMUM=3.5"]
    with build_lock(root):
        if action in ("fetch", "fetch-profiles"):
            tree_at_revision(profiles, UPSTREAM_URL, P3C_PROFILES_COMMIT, P3C_PROFILE_PATHS)
            verify_p3c_profile_source(profiles)
            if action == "fetch-profiles":
                return
        if action == "fetch":
            tree_at_revision(upstream, UPSTREAM_URL, UPSTREAM_COMMIT)
            verify_upstream(upstream)
            dependency_recipes = root / "dependency-recipes"
            tree_at_revision(dependency_recipes, UPSTREAM_URL, DEPENDENCY_RECIPES_COMMIT)
            verify_upstream(dependency_recipes, DEPENDENCY_RECIPES_COMMIT)
            return
        verify_upstream(upstream)
        if action in ("configure-deps", "deps"):
            dependency_recipes = root / "dependency-recipes"
            if not (dependency_recipes / "deps").is_dir():
                parser.error("Run fetch to obtain the pinned dependency recipe checkout.")
            verify_upstream(dependency_recipes, DEPENDENCY_RECIPES_COMMIT)
            verify_p3c_profile_source(profiles)
            command("cmake", "-S", RECIPES / "dependencies", "-B", deps_build, *common,
                    f"-DE0_OMC_SOURCE:PATH={profiles}",
                    f"-DE0_UPSTREAM={dependency_recipes}", f"-DE0_DOWNLOAD_DIR={root / 'downloads'}",
                    f"-DE0_INNER_JOBS={options.jobs}")
            if action == "deps":
                command("cmake", "--build", deps_build, "--target", "e0_deps", "--parallel", 1)
                verify_omc(prefix, selected)
            return
        if action in ("configure-core", "core", "export"):
            if not (prefix / ".e0-platform").is_file():
                parser.error("Build the dependencies for the selected platform first.")
            verify_omc(prefix, selected)
            patched = patched_tree(root, upstream)
            if action == "export":
                args = ["--sdk-zero-provenance", options.sdk_zero_provenance] if options.sdk_zero_provenance else []
                command(sys.executable, REPO / "scripts/export-native.py", "--platform", selected,
                        "--build", platform_build, "--prefix", prefix, "--upstream", patched,
                        "--dependency-build", deps_build, *args)
                return
            query = platform_build / ".cmake/api/v1/query/codemodel-v2"
            query.parent.mkdir(parents=True, exist_ok=True)
            query.touch()
            command("cmake", "-S", RECIPES / "core-291", "-B", platform_build, *common,
                    f"-DE0_UPSTREAM={patched}",
                    f"-DCMAKE_PROJECT_E0SlicerCore_INCLUDE={REPO / 'core/Attach.cmake'}")
            if action == "core":
                default_targets = ["StudioHost", "StudioLinkProbe"] if selected == "macos" else ["E0LinkProbe", "StudioLinkProbe"]
                targets = options.target or default_targets
                command("cmake", "--build", platform_build, "--target", *targets, "--parallel", options.jobs)
            return
        if not options.overlay or not options.overlay.is_file():
            parser.error("Supply the qualified runtime .xcconfig generated by studio-runtime-link.py prepare.")
        verify_p3c_profile_source(profiles)
        command("xcodegen", "generate", "--spec", REPO / "Studio/project.yml")
        derived = root / f"app-{selected}-{options.configuration}"
        production_app = options.configuration == "Release" and not options.build_for_testing
        compiler_settings = []
        if options.configuration == "Release":
            compiler_settings += [f"STUDIO_RELEASE_SOURCE_ROOT={REPO.resolve()}",
                                  f"STUDIO_RELEASE_BUILD_ROOT={root}"]
            if options.jobs == 1:
                compiler_settings.append("SWIFT_COMPILATION_MODE=singlefile")
            if production_app:
                # Production build settings also reach Xcode's SwiftPM targets.
                # Test targets must retain real #filePath fixture lookup paths.
                maps = [(REPO.resolve(), "/polyform/source"), (root, "/polyform/build"),
                        ("$(SDKROOT)", "/polyform/sdk"), ("$(TOOLCHAIN_DIR)", "/polyform/toolchain")]
                swift = " ".join(f'-file-prefix-map "{old}={new}"' for old, new in maps)
                clang = " ".join(f'"-ffile-prefix-map={old}={new}"' for old, new in maps)
                compiler_settings += [
                    f"OTHER_SWIFT_FLAGS=$(inherited) {swift} -file-compilation-dir /polyform/build",
                    f"OTHER_CFLAGS=$(inherited) {clang} -fdebug-compilation-dir=/polyform/build",
                    f"OTHER_CPLUSPLUSFLAGS=$(inherited) {clang} -fdebug-compilation-dir=/polyform/build",
                    "DEPLOYMENT_POSTPROCESSING=YES", "STRIP_INSTALLED_PRODUCT=YES", "STRIP_STYLE=debugging",
                ]
        command("xcodebuild", "-project", REPO / "Studio/Studio.xcodeproj", "-scheme", "Studio",
                "-configuration", options.configuration, "-sdk", SDK[selected], "-destination",
                "generic/platform=iOS Simulator" if selected == "simulator" else "generic/platform=iOS",
                "-derivedDataPath", derived,
                "-clonedSourcePackagesDirPath", root / "swift-packages", "-onlyUsePackageVersionsFromResolvedFile",
                "-xcconfig", options.overlay.resolve(), "-jobs", options.jobs, "CODE_SIGNING_ALLOWED=NO",
                f"STUDIO_UPSTREAM_SOURCE={upstream}", f"STUDIO_P3C_PROFILE_SOURCE={profiles}", *compiler_settings,
                "build-for-testing" if options.build_for_testing else "build")
        if production_app:
            strip_release_debug_map(derived, SDK[selected])


if __name__ == "__main__":
    main()
