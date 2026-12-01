import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
import uuid

from controller.server.bambu_bridge import BambuBridge, BambuBridgeConfigError, parse_config, SUMMARY_KEYS
from controller.server.service import ControllerService

FAKE_BRIDGE = """import json, sys
print(json.dumps({{"event": "started", "plugin_version": "02.08.02.60", "signed_in": True, "control_commands": False}}), flush=True)
print(json.dumps({{"event": "connection", "server_connected": True, "return_code": 0, "reason_code": 0}}), flush=True)
print(json.dumps({{"event": "status", "summary": {{"job_state": "IDLE", "bed_temp": 27.0, "secret_extra": "x"}}}}), flush=True)
for line in sys.stdin:
    cmd = json.loads(line).get("cmd")
    if cmd == "shutdown":
        break
    print(json.dumps({{"event": "error", "code": "seen_" + cmd}}), flush=True)
"""


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class BambuBridgeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.exe = self.root / "fake-bridge"
        script = self.root / "fake_bridge.py"
        script.write_text(FAKE_BRIDGE.format())
        # The interpreter path may contain spaces, which a #! line cannot hold.
        self.exe.write_text('#!/bin/sh\nexec "{}" -B "{}" "$@"\n'.format(sys.executable, script))
        self.exe.chmod(0o700)
        self.plugin = self.root / "libfake.dylib"
        self.plugin.write_bytes(b"plugin")
        self.config = {"executable": str(self.exe), "executable_sha256": sha(self.exe), "plugin": str(self.plugin),
                       "plugin_sha256": sha(self.plugin), "root": str(self.root), "cert_dir": str(self.root)}

    def tearDown(self):
        self.tmp.cleanup()

    def wait(self, predicate, seconds=5):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if predicate():
                return True
            time.sleep(0.02)
        return False

    def test_config_is_closed_and_absolute(self):
        self.assertEqual(parse_config(self.config)["plugin"], str(self.plugin))
        for bad in ({}, dict(self.config, extra="x"), dict(self.config, plugin="relative.dylib"),
                    dict(self.config, executable_sha256="ABC"), dict(self.config, root=1)):
            with self.subTest(bad=bad), self.assertRaises(BambuBridgeConfigError):
                parse_config(bad)

    def test_lines_update_closed_snapshot_and_drop_unknown_fields(self):
        now = [100.0]
        bridge = BambuBridge(self.config, clock=lambda: now[0])
        bridge.handle_line('{"event":"started","plugin_version":"02.08.02.60","signed_in":true}')
        bridge.handle_line('{"event":"connection","server_connected":true}')
        bridge.handle_line(json.dumps({"event": "status", "summary": {"job_state": "IDLE", "ams_units": [], "token": "nope"}}))
        now[0] = 102.5
        snap = bridge.snapshot()
        self.assertEqual(snap["summary"], {"job_state": "IDLE", "ams_units": []})
        self.assertEqual(snap["status_age_seconds"], 2.5)
        self.assertTrue(snap["signed_in"]); self.assertTrue(snap["server_connected"])
        self.assertFalse(snap["control_commands"])
        self.assertEqual(snap["source"], "bambu_network_library")
        for garbage in ("", "not json", "[]", '{"event":"status","summary":"x"}', "x" * 300000,
                        '{"event":"error","code":"bad code with spaces"}'):
            bridge.handle_line(garbage)
        self.assertEqual(bridge.snapshot()["summary"], {"job_state": "IDLE", "ams_units": []})
        self.assertEqual(bridge.snapshot()["last_error"], "bridge_error")

    def test_status_summary_projects_only_protocol_fields(self):
        bridge = BambuBridge(self.config)
        allowed = {key: index for index, key in enumerate(sorted(SUMMARY_KEYS))}
        private = {"access_code": "synthetic", "relay_secret": "synthetic", "camera_url": "synthetic"}
        bridge.handle_line(json.dumps({"event": "status", "summary": {**allowed, **private}}))
        self.assertEqual(bridge.snapshot()["summary"], allowed)

    def test_only_read_requests_can_be_written(self):
        bridge = BambuBridge(self.config)
        for name in ("set_light", "home", "print", "shutdown", ""):
            with self.subTest(name=name), self.assertRaises(ValueError):
                bridge.request(name)
        self.assertFalse(bridge.request("get_status"))  # not running yet

    def test_runs_supervised_process_and_shuts_down(self):
        bridge = BambuBridge(self.config)
        bridge.start()
        try:
            self.assertTrue(self.wait(lambda: bridge.snapshot()["summary"] is not None))
            snap = bridge.snapshot()
            self.assertEqual(snap["summary"], {"job_state": "IDLE", "bed_temp": 27.0})
            self.assertTrue(snap["running"])
            self.assertTrue(bridge.request("refresh"))
            self.assertTrue(self.wait(lambda: bridge.snapshot()["last_error"] == "seen_refresh"))
        finally:
            self.assertTrue(bridge.shutdown())
        self.assertFalse(bridge.snapshot()["running"])

    def test_changed_files_are_never_launched(self):
        launched = []
        bridge = BambuBridge(dict(self.config, plugin_sha256="0" * 64), popen=lambda *a, **k: launched.append(a))
        bridge._run_once()
        self.assertEqual(launched, [])
        self.assertEqual(bridge.snapshot()["last_error"], "bridge_files_changed")

    def test_status_includes_bridge_only_when_configured(self):
        service = ControllerService(self.root / "state", str(uuid.uuid4()))
        try:
            self.assertNotIn("bambu_status", service.status())
            service.bambu_bridge = BambuBridge(self.config)
            status = service.status()
            self.assertEqual(status["bambu_status"]["schema_version"], 1)
            self.assertFalse(status["bambu_status"]["control_commands"])
        finally:
            service.close()


if __name__ == "__main__":
    unittest.main()
