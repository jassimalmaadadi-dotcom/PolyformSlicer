import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import check_project


def load_quick_gate():
    file = Path(__file__).resolve().parents[1] / "check.py"
    spec = importlib.util.spec_from_file_location("polyform_quick_gate", file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_native_builder():
    script_dir = Path(__file__).resolve().parents[1]
    spec = importlib.util.spec_from_file_location("polyform_native_build", script_dir / "native-build.py")
    builder = importlib.util.module_from_spec(spec)
    with patch.object(sys, "path", [str(script_dir), *sys.path]):
        spec.loader.exec_module(builder)
    return builder


class ReleaseGateTests(unittest.TestCase):
    def test_metadata_matches_public_build_inputs(self):
        self.assertEqual(check_project.validate(check_project.ROOT), [])

    @unittest.skipIf(os.name == "nt", "Native builder uses POSIX file locks")
    def test_default_ios_core_build_creates_both_export_probes(self):
        builder = load_native_builder()
        cases = [
            ("device", [], ("E0LinkProbe", "StudioLinkProbe")),
            ("simulator", [], ("E0LinkProbe", "StudioLinkProbe")),
            ("macos", [], ("StudioHost", "StudioLinkProbe")),
            ("device", ["--target", "StudioLinkProbe"], ("StudioLinkProbe",)),
        ]
        with tempfile.TemporaryDirectory() as directory, patch.object(builder.platform, "system", return_value="Darwin"), \
                patch.object(builder.platform, "machine", return_value="arm64"), \
                patch.object(builder.shutil, "which", return_value="/usr/bin/ninja"), \
                patch.object(builder, "verify_upstream"), patch.object(builder, "patched_tree", return_value=Path(directory)), \
                patch.object(builder, "command") as command:
            root = Path(directory)
            for platform, extra, expected in cases:
                with self.subTest(platform=platform, explicit_targets=extra):
                    prefix = root / f"prefix-{platform}"
                    prefix.mkdir(exist_ok=True)
                    (prefix / ".e0-platform").touch()
                    argv = ["native-build.py", "core", "--platform", platform,
                            "--build-directory", str(root), *extra]
                    with patch.object(sys, "argv", argv), patch.object(builder, "verify_omc") as verify_omc:
                        builder.main()
                    verify_omc.assert_called_once_with(prefix.resolve(), platform)
                    actual = command.call_args.args
                    self.assertEqual(actual[:3], ("cmake", "--build", root / f"core-{platform}"))
                    self.assertEqual(actual[4:-2], expected)

    @unittest.skipIf(os.name == "nt", "Native builder uses POSIX file locks")
    def test_production_ios_app_strips_debug_map_after_build(self):
        builder = load_native_builder()
        cases = [
            ("device", "Release", [], True),
            ("simulator", "Release", [], True),
            ("device", "Release", ["--build-for-testing"], False),
            ("simulator", "Debug", [], False),
        ]
        with tempfile.TemporaryDirectory() as directory, patch.object(builder.platform, "system", return_value="Darwin"), \
                patch.object(builder.platform, "machine", return_value="arm64"), \
                patch.object(builder, "verify_upstream"), patch.object(builder, "verify_p3c_profile_source") as profile_preflight, \
                patch.dict(builder.os.environ, {"STUDIO_P3C_PROFILE_SOURCE": str(Path(directory) / "p3c-profiles")}), \
                patch.object(builder, "command") as command, \
                patch.object(builder.subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], 1, "", "Studio: code object is not signed at all")) as signing_metadata:
            root = Path(directory).resolve()
            overlay = root / "qualified.xcconfig"
            overlay.touch()
            for platform, configuration, extra, should_strip in cases:
                with self.subTest(platform=platform, configuration=configuration, testing=bool(extra)):
                    sdk = builder.SDK[platform]
                    executable = (root / f"app-{platform}-{configuration}/Build/Products"
                                  / f"{configuration}-{sdk}/Studio.app/Studio")
                    executable.parent.mkdir(parents=True, exist_ok=True)
                    executable.touch()
                    command.reset_mock()
                    signing_metadata.reset_mock()
                    argv = ["native-build.py", "app", "--platform", platform, "--configuration", configuration,
                            "--build-directory", str(root), "--overlay", str(overlay), *extra]
                    with patch.object(sys, "argv", argv):
                        builder.main()
                    calls = [entry.args for entry in command.call_args_list]
                    self.assertEqual(calls[1][0], "xcodebuild")
                    self.assertIn("CODE_SIGNING_ALLOWED=NO", calls[1])
                    self.assertIn(f"STUDIO_P3C_PROFILE_SOURCE={root / 'p3c-profiles'}", calls[1])
                    profile_preflight.assert_called_with(root / "p3c-profiles")
                    self.assertEqual(calls[2:], [("xcrun", "--sdk", sdk, "strip", "-S", "-T", executable)] if should_strip else [])
                    self.assertEqual(signing_metadata.call_count, int(should_strip))

    @unittest.skipIf(os.name == "nt", "Native builder uses POSIX file locks")
    def test_apple_release_strip_protects_certificate_signed_apps(self):
        builder = load_native_builder()
        with tempfile.TemporaryDirectory() as directory, patch.object(builder, "command") as command, \
                patch.object(builder.subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], 0, "", "Authority=fixture signing authority")) as signing_metadata:
            root = Path(directory).resolve()
            app = root / "Build/Products/Release-iphoneos/Studio.app"
            app.mkdir(parents=True)
            (app / "Studio").touch()
            with self.assertRaisesRegex(RuntimeError, "could not be verified as unsigned"):
                builder.strip_release_debug_map(root, "iphoneos")
            (app / "embedded.mobileprovision").touch()
            signing_metadata.reset_mock()
            with self.assertRaisesRegex(RuntimeError, "provisioning profile"):
                builder.strip_release_debug_map(root, "iphoneos")
            signing_metadata.assert_not_called()
            command.assert_not_called()

    def test_extracted_archive_records_its_own_receipt(self):
        import hashlib
        gate = load_quick_gate()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = b"source receipt"
            (root / "SOURCE_SNAPSHOT.json").write_bytes(marker)
            self.assertEqual(gate.source_identity(root), {
                "commit": None, "uncommitted_changes": None,
                "source_receipt_sha256": hashlib.sha256(marker).hexdigest(),
            })

    @unittest.skipIf(os.name == "nt", "POSIX process-group semantics")
    def test_timed_out_builder_can_forward_termination_before_force_stop(self):
        import signal
        import subprocess
        from unittest.mock import MagicMock, patch, call
        gate = load_quick_gate()
        process = MagicMock()
        process.pid = 123
        process.wait.side_effect = [subprocess.TimeoutExpired("builder", 1), 0, 0]
        with tempfile.TemporaryDirectory() as directory, patch.object(gate.subprocess, "Popen", return_value=process), \
                patch.object(gate.os, "killpg") as send_signal:
            code, _ = gate.run(["builder"], cwd=directory, limit=1, log=Path(directory) / "build.log")
        self.assertEqual(code, "time limit")
        self.assertEqual(send_signal.call_args_list, [call(process.pid, signal.SIGTERM), call(process.pid, signal.SIGKILL)])

    def test_zero_and_skipped_only_discovery_do_not_pass(self):
        gate = load_quick_gate()
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "result.log"
            for output, expected in [("Ran 0 tests in 0.1s\nOK", False),
                                     ("Ran 2 tests in 0.1s\nOK (skipped=2)", False),
                                     ("Ran 2 tests in 0.1s\nOK (skipped=1)", True),
                                     ("Ran 2 tests in 0.1s\nFAILED (errors=1)", False),
                                     ("no runner result", False)]:
                with self.subTest(output=output):
                    log.write_text(output)
                    self.assertEqual(gate.unittest_counts(log)[0], expected)
