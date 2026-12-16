#!/usr/bin/env python3
"""One command that says whether the project works.

    scripts/check.py            companion, relay, script and spelling checks (about 3 minutes)
    scripts/check.py --native   also build and run the engine adapter's Mac test programs
    scripts/check.py --app      also build the iPad app and run its unit tests in a simulator
    scripts/check.py --all      everything above

Nothing here talks to a printer, the live companion, the relay or a physical iPad.
Every step has a time limit. The exit code is 0 only when every part that ran passed.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

NATIVE = Path(__file__).resolve().parents[1]
CHECK_ROOT = Path(os.environ.get("STUDIO_CHECK_ROOT", NATIVE / "build" / "qa")).expanduser().resolve()
NATIVE_TESTS = ["StudioProfileTests", "StudioEngineMaintenanceTests", "StudioDocumentTests", "StudioSettingsSchemaTests", "StudioPackageTests",
                "StudioThumbnailTests", "StudioThumbnailDispatchTests", "StudioThumbnailSparseSafetyTests",
                "StudioThumbnailSparseRasterTests", "StudioRetainedPackageTests", "StudioPaintPreflightTests"]
results = []


def run(command, *, cwd=NATIVE, limit, log, env=None):
    """Run one bounded step; the whole process group is stopped at the limit."""
    started = time.monotonic()
    with open(log, "w") as output:
        try:
            process = subprocess.Popen(command, cwd=cwd, stdout=output, stderr=subprocess.STDOUT,
                                       env=env, start_new_session=os.name != "nt")
        except FileNotFoundError:
            output.write(f"Required program or working directory missing for {Path(command[0]).name}\n")
            return 127, time.monotonic() - started
        try:
            code = process.wait(timeout=limit)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
            if os.name == "nt":
                subprocess.run(["taskkill", "/PID", str(process.pid), "/T", "/F"], capture_output=True)
            else:
                # The native builder owns another compiler process group. SIGTERM
                # lets it forward cancellation before the runner reaps it.
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                    process.wait(timeout=12)
                except (subprocess.TimeoutExpired, ProcessLookupError):
                    pass
                finally:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            process.wait()
            if isinstance(error, KeyboardInterrupt):
                raise
            code = "time limit"
    return code, time.monotonic() - started


def record(part, ok, detail, log=None):
    results.append({"part": part, "ok": bool(ok), "detail": detail, "log": str(log) if log else None})
    print(f"{'PASS' if ok else 'FAIL'}  {part}: {detail}" + ("" if ok or not log else f"  (log: {log})"), flush=True)
    if not ok and log and Path(log).is_file():
        failures = 0
        with Path(log).open(errors="replace") as report:
            for line in report:
                case = re.fullmatch(r"(FAIL|ERROR): (test_[A-Za-z0-9_]+) \(([A-Za-z_][A-Za-z0-9_.]+)\)\n", line)
                if case:
                    print(f"      {case[1]} {case[3]}", flush=True)
                    failures += 1
                    if failures == 12:
                        break


def companion_python():
    """A Python with the companion's own dependencies (websockets, aioquic)."""
    explicit = os.environ.get("STUDIO_COMPANION_PYTHON")
    candidates = [explicit] if explicit else [sys.executable]
    if not explicit:
        for applications in (Path.home() / "Applications", Path("/Applications")):
            for app_name in ("PolyformSlicer Companion.app", "Studio Companion.app"):
                directory = applications / app_name / "Contents/Resources/FreshRuntime/python/bin"
                candidates.extend(directory / name for name in ("python3", "python3.13", "python3.12"))
    for candidate in candidates:
        if not Path(candidate).is_file():
            continue
        probe = subprocess.run([candidate, "-B", "-c", "import websockets, aioquic"], capture_output=True)
        if probe.returncode == 0:
            return str(candidate)
    return None


def unittest_counts(log):
    text = Path(log).read_text(errors="replace")
    ran = re.findall(r"^Ran (\d+) tests? in", text, re.M)
    verdict = re.findall(r"^(OK|FAILED)(?: \((.*)\))?$", text, re.M)
    if not ran or not verdict:
        return False, "no result line"
    status, extra = verdict[-1]
    skips = re.search(r"skipped=(\d+)", extra or "")
    exercised = int(ran[-1]) - (int(skips.group(1)) if skips else 0)
    return status == "OK" and exercised > 0 and not re.search(r"failures|errors", extra or ""), f"{ran[-1]} tests" + (f", {extra}" if extra else "")


def companion(logs):
    python = companion_python()
    if python is None:
        record("companion", False, "no Python with websockets and aioquic found (set STUDIO_COMPANION_PYTHON)")
        return
    env = {**os.environ, "PYTHONDONTWRITEBYTECODE": "1"}
    log = logs / "companion-controller.log"
    code, _ = run([python, "-B", "-m", "unittest", "discover", "-s", "controller/tests"],
                  limit=300, log=log, env=env)
    ok, detail = unittest_counts(log)
    record("companion controller", code == 0 and ok, detail if code != "time limit" else "time limit", log)
    log = logs / "companion-server.log"
    code, _ = run([python, "-B", "-m", "unittest", "discover", "-s", "controller/server/tests"], limit=600, log=log, env=env)
    ok, detail = unittest_counts(log)
    record("companion server", code == 0 and ok, detail if code != "time limit" else "time limit", log)


def relay(logs):
    node = shutil.which("node")
    if node is None:
        record("relay worker", False, "node not found")
        return
    passed = failed = skipped = 0
    for test in sorted((NATIVE / "controller/cloudflare").glob("*.test.mjs")):
        log = logs / f"relay-{test.stem}.log"
        code, _ = run([node, "--test", test.name], cwd=test.parent, limit=300, log=log)
        text = log.read_text(errors="replace")
        passed += sum(map(int, re.findall(r"^# pass (\d+)", text, re.M)))
        skipped += sum(map(int, re.findall(r"^# skipped (\d+)", text, re.M)))
        reported_failures = sum(map(int, re.findall(r"^# fail (\d+)", text, re.M)))
        failed += reported_failures + int(code != 0 and reported_failures == 0)
    record("relay worker", failed == 0 and passed > 0, f"{passed} passed, {failed} failed, {skipped} skipped", logs)


def scripts(logs):
    log = logs / "script-tests.log"
    code, _ = run([sys.executable, "-B", "-m", "unittest", "discover", "-s", "scripts/tests"], limit=300, log=log)
    ok, detail = unittest_counts(log)
    record("script tests", code == 0 and ok, detail, log)
    log = logs / "spelling.log"
    code, _ = run([sys.executable, "scripts/check-ui-spelling.py"], limit=120, log=log)
    record("spelling", code == 0, (log.read_text(errors="replace").strip().splitlines() or ["no output"])[-1], log)


def release_tools(logs):
    log = logs / "release-tests.log"
    code, _ = run([sys.executable, "-B", "-m", "unittest", "discover", "-s", "scripts/release"],
                  limit=300, log=log)
    ok, detail = unittest_counts(log)
    record("release tooling", code == 0 and ok, detail, log)


def native(logs):
    log = logs / "native-build.log"
    from native_inputs import BUILD, upstream_source
    build = BUILD / "core-macos"
    resources = upstream_source() / "resources"
    command = [sys.executable, "scripts/native-build.py", "core", "--platform", "macos", "--jobs", "2"]
    for target in ["StudioHost", *NATIVE_TESTS]:
        command += ["--target", target]
    code, seconds = run(command, limit=2700, log=log)
    if code != 0:
        record("native build (Mac)", False, f"exit {code}", log)
        return
    record("native build (Mac)", True, f"{seconds:.0f} s")
    bridge = NATIVE / "fixtures/painted-two-material-bridge.3mf"
    bad = []
    for name in NATIVE_TESTS:
        log = logs / f"native-{name}.log"
        scratch = Path(tempfile.mkdtemp(prefix=f"{name}-", dir=logs)).resolve()
        output = str(scratch / "output")
        # Most programs take <resources> <new output folder>; three take a single argument.
        arguments = {"StudioThumbnailTests": [output], "StudioPaintPreflightTests": [output],
                     "StudioThumbnailSparseRasterTests": [str(bridge)]}.get(name, [str(resources), output])
        code, _ = run([str(build / name), *arguments], limit=1800, log=log, env={**os.environ, "TMPDIR": str(scratch)})
        if code == 0:
            shutil.rmtree(scratch)
        else:
            bad.append(f"{name} (exit {code}, artifacts in {scratch.name})")
    record("native tests (Mac)", not bad, f"{len(NATIVE_TESTS) - len(bad)} of {len(NATIVE_TESTS)} programs passed"
           + (f"; failing: {'; '.join(bad)}" if bad else ""), logs)


def selected_overlay(platform):
    explicit = os.environ.get("STUDIO_SIM_OVERLAY")
    if explicit:
        path = Path(explicit)
        path = path if path.is_absolute() else NATIVE / path
        return path if path.is_file() else None
    found = list((NATIVE / "build/runtime").glob(platform + "-*/StudioRuntimeLink.xcconfig"))
    return found[0] if len(found) == 1 else None


def app(logs, simulator, derived, simulator_os=None):
    from native_inputs import p3c_profile_source, verify_p3c_profile_source

    profiles = p3c_profile_source()
    try:
        verify_p3c_profile_source(profiles)
    except (SystemExit, OSError, subprocess.CalledProcessError) as exc:
        record("app resources", False, str(exc))
        return
    studio = NATIVE / "Studio"
    code, _ = run(["xcodegen", "generate"], cwd=studio, limit=300, log=logs / "xcodegen.log")
    if code != 0:
        record("Xcode project", False, f"xcodegen exit {code}", logs / "xcodegen.log")
        return
    overlay = selected_overlay("simulator")
    if overlay is None:
        record("app build", False, "set STUDIO_SIM_OVERLAY to one existing qualified simulator xcconfig")
        return
    derived = derived.resolve()
    derived.parent.mkdir(parents=True, exist_ok=True)
    base = ["xcodebuild", "-project", "Studio.xcodeproj", "-scheme", "Studio", "-configuration", "Release",
            "-xcconfig", str(overlay), "-derivedDataPath", str(derived),
            "-clonedSourcePackagesDirPath", str(CHECK_ROOT / "SourcePackages"), "-jobs", "2",
            "-onlyUsePackageVersionsFromResolvedFile",
            f"STUDIO_P3C_PROFILE_SOURCE={profiles}",
            # Signed "to run locally": without a signature the simulator refuses keychain access.
            "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO"]
    destination = ["-destination", f"platform=iOS Simulator,name={simulator}" + (f",OS={simulator_os}" if simulator_os else "")]
    log = logs / "app-build.log"
    code, seconds = run([*base, *destination, "build-for-testing"], cwd=studio, limit=2700, log=log)
    errors = len(re.findall(r" error: ", log.read_text(errors="replace")))
    record("app build", code == 0, f"{seconds:.0f} s" if code == 0 else f"exit {code}, {errors} compiler errors", log)
    if code != 0:
        return
    log = logs / "app-unit-tests.log"
    bundle = logs / "unit-tests.xcresult"
    # The direct-link loopback class needs its own switch and a throwaway identity, so it runs on its own.
    direct = "StudioModelTests/StudioDirectQualifiedLoopbackTests"
    testing = ["-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never", "test-without-building"]
    code, seconds = run([*base, *destination, "-only-testing:StudioModelTests", "-skip-testing:" + direct,
                         "-resultBundlePath", str(bundle), *testing], cwd=studio, limit=7200, log=log)
    record("app unit tests", *unit_summary(log, code, seconds), log)
    identity = logs / "synthetic-quic"
    identity.mkdir(mode=0o700)
    subject = "/CN=studio-synthetic-check"
    made = subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", subject,
                           "-keyout", str(identity / "fixture.key"), "-out", str(identity / "fixture.crt")], capture_output=True)
    made = made.returncode or subprocess.run(["/usr/bin/openssl", "pkcs12", "-export", "-inkey", str(identity / "fixture.key"),
                           "-in", str(identity / "fixture.crt"), "-name", "studio-synthetic-check",
                           "-passout", "pass:synthetic-fixture-only", "-out", str(identity / "fixture.p12")], capture_output=True).returncode
    if made:
        record("app direct-link tests", False, "could not create the throwaway test identity")
        return
    log = logs / "app-direct-link-tests.log"
    environment = {**os.environ, "TEST_RUNNER_STUDIO_DIRECT_LINK": "1", "TEST_RUNNER_STUDIO_DIRECT_LINK_ONLY": "0",
                   "TEST_RUNNER_STUDIO_SYNTHETIC_QUIC_P12": str(identity / "fixture.p12")}
    code, seconds = run([*base, *destination, "-only-testing:" + direct, *testing], cwd=studio, limit=1800, log=log, env=environment)
    record("app direct-link tests", *unit_summary(log, code, seconds), log)


def unit_summary(log, code, seconds):
    text = Path(log).read_text(errors="replace")
    passed = len(re.findall(r"^Test Case '.*' passed \(", text, re.M))
    failed = len(set(re.findall(r"^Test Case '(.*)' failed \(", text, re.M)))
    skipped = len(re.findall(r"^Test Case '.*' skipped \(", text, re.M))
    crashed = len(re.findall(r"Restarting after unexpected exit", text))
    detail = f"{passed} passed, {failed} failed, {skipped} skipped" + (f", {crashed} crash restarts" if crashed else "") + f", {seconds:.0f} s"
    return (code == 0 and passed > 0 and failed == 0 and crashed == 0), (detail if code != "time limit" else detail + ", time limit")


def source_identity(root):
    receipt = root / "SOURCE_SNAPSHOT.json"
    digest = hashlib.sha256(receipt.read_bytes()).hexdigest() if receipt.is_file() else None
    head, dirty = None, None
    if (root / ".git").exists() and shutil.which("git"):
        result = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=root, capture_output=True, text=True)
        if result.returncode == 0:
            head = result.stdout.strip()
            status = subprocess.run(["git", "status", "--porcelain"], cwd=root, capture_output=True, text=True)
            if status.returncode == 0:
                dirty = bool(status.stdout.strip())
    return {"commit": head, "uncommitted_changes": dirty, "source_receipt_sha256": digest}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--native", action="store_true")
    parser.add_argument("--app", action="store_true")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--simulator", default=os.environ.get("STUDIO_SIMULATOR_NAME", "iPad Air 13-inch (M4)"))
    parser.add_argument("--simulator-os", default=os.environ.get("SIM_OS"))
    parser.add_argument("--derived-data-path", type=Path,
                        default=Path(os.environ.get("STUDIO_DEV_DD", str(CHECK_ROOT / "DerivedData"))))
    parser.add_argument("--skip-quick", action="store_true", help="skip the companion, relay, script and spelling checks")
    args = parser.parse_args()
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f") + f"-{os.getpid()}"
    logs = CHECK_ROOT / "results" / f"check-{stamp}"
    logs.mkdir(parents=True)
    scratch = CHECK_ROOT / "scratch" / stamp
    scratch.mkdir(parents=True)
    os.environ["TMPDIR"] = str(scratch) + "/"
    tempfile.tempdir = str(scratch)
    identity = source_identity(NATIVE)
    label = identity["commit"] or (identity["source_receipt_sha256"] or "source directory")[:16]
    suffix = " plus uncommitted changes" if identity["uncommitted_changes"] else ""
    print(f"Studio check at {label}{suffix}. Logs in {logs}", flush=True)
    if not args.skip_quick:
        companion(logs)
        relay(logs)
        scripts(logs)
        release_tools(logs)
    if args.native or args.all:
        native(logs)
    if args.app or args.all:
        app(logs, args.simulator, args.derived_data_path, args.simulator_os)
    ok = bool(results) and all(item["ok"] for item in results)
    (logs / "summary.json").write_text(json.dumps({**identity, "scratch": str(scratch), "ok": ok, "parts": results}, indent=2) + "\n")
    print(("ALL PASSED" if ok else "NOT PASSING") + f": {sum(i['ok'] for i in results)} of {len(results)} parts", flush=True)
    # Evidence and scratch survive both successful and failed runs. Cleanup is a
    # separate, explicitly authorized operation; never prune previous runs here.
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
