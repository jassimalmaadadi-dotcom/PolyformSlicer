#!/usr/bin/env python3
"""Command-only handoff regressions. This never queries or launches a device."""
import importlib.util
from pathlib import Path
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/studio-device-handoff.py"
spec = importlib.util.spec_from_file_location("studio_device_handoff", SCRIPT)
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)


class HandoffCommandTests(unittest.TestCase):
    def test_normal_launch_has_no_empty_environment_override(self):
        command = handoff.normal_launch_command("fixture-device", Path("/tmp/fixture-launch.json"))
        self.assertEqual(command[:5], ["xcrun", "devicectl", "device", "process", "launch"])
        self.assertNotIn("--environment-variables", command)
        self.assertNotIn("{}", command)
        self.assertIn("--terminate-existing", command)
        self.assertEqual(command[-1], "org.polyform.Studio")
        self.assertEqual(command[command.index("--device") + 1], "fixture-device")
        self.assertEqual(command[command.index("--json-output") + 1], "/tmp/fixture-launch.json")

    def test_child_environment_is_removed_without_mutating_parent_environment(self):
        environment = {
            "PATH": "/usr/bin", "DEVELOPER_DIR": "/fixture/Xcode/Contents/Developer",
            "DEVICECTL_CHILD_STUDIO_UI_TEST_SESSION": "fixture-session",
            "DEVICECTL_CHILD_STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "DEVICECTL_CHILD_OTHER": "fixture-value", "ORDINARY": "preserved",
        }
        cleaned = handoff.handoff_environment(environment)
        self.assertFalse(any(key.startswith("DEVICECTL_CHILD_") for key in cleaned))
        self.assertEqual(cleaned, {key: value for key, value in environment.items()
                                   if not key.startswith("DEVICECTL_CHILD_")})
        self.assertIn("DEVICECTL_CHILD_OTHER", environment)

    def test_production_runner_uses_clean_environment_and_launch_builder(self):
        # These checks keep the command-only boundary coupled to the live runner.
        import ast
        tree = ast.parse(SCRIPT.read_text())
        main = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "main")
        calls = [node for node in ast.walk(main) if isinstance(node, ast.Call)]
        self.assertTrue(any(isinstance(node.func, ast.Name) and node.func.id == "handoff_environment" for node in calls))
        self.assertTrue(any(isinstance(node.func, ast.Name) and node.func.id == "normal_launch_command" for node in calls))
        subprocess_calls = [node for node in calls if isinstance(node.func, ast.Attribute)
                            and isinstance(node.func.value, ast.Name) and node.func.value.id == "subprocess"
                            and node.func.attr == "run"]
        self.assertEqual(len(subprocess_calls), 1)
        self.assertTrue(any(item.arg == "env" and isinstance(item.value, ast.Name) and item.value.id == "env"
                            for item in subprocess_calls[0].keywords))


if __name__ == "__main__":
    unittest.main()
