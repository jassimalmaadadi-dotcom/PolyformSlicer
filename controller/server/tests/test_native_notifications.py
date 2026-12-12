"""Native push uses synthetic receipts and APNs transport, with no printer helper."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest import mock
import uuid

from controller.server.native_server import NativeControllerService, NativeReportSink, start_native_notifications
from controller.server.notification_runtime import NATIVE_CONFIG, NATIVE_KEY
from controller.server.task_observation import TaskStreamReceipt


class NativeNotificationTests(unittest.TestCase):
    serial = "SYNTHETICPRIMARY1"
    printer_key = hashlib.sha256(serial.encode()).hexdigest()
    installation_id = "11111111-1111-4111-8111-111111111111"

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.environ.get("STUDIO_TEST_TMP"))
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.private = root / "private"
        self.private.mkdir(mode=0o700)
        self.config = self.private / NATIVE_CONFIG
        self.key = self.private / NATIVE_KEY
        self.service = NativeControllerService(root / "state", str(uuid.uuid4()))
        self.addCleanup(self.service.close)
        self.delivered = threading.Event()

    def write_config(self, value=None):
        if value is None:
            value = {"schema_version": 1, "enabled": True, "printer_serial_sha256": self.printer_key,
                     "apns": {"topic": "org.polyform.Studio", "environment": "development",
                              "key_id": "K" * 10, "team_id": "T" * 10}}
        self.config.write_text(json.dumps(value))
        self.config.chmod(0o600)
        return value

    def start(self, *, authorize=True, expected_serial=None):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        for name in ("httpx", "h2", "cryptography"):
            stack.enter_context(mock.patch.dict("sys.modules", {name: SimpleNamespace()}))
        self.request = stack.enter_context(mock.patch(
            "controller.server.notification_runtime.http2_request", side_effect=self.record_delivery))
        if authorize:
            self.auth = stack.enter_context(mock.patch(
                "controller.server.notification_runtime.APNsTokenAuthorization.from_private_key",
                return_value=lambda: "synthetic-token"))
        messages = io.StringIO()
        with contextlib.redirect_stderr(messages):
            start_native_notifications(self.service, self.private, expected_serial or self.serial)
        return messages.getvalue()

    def record_delivery(self, url, headers, payload):
        self.delivered.set()
        return 200, {}, b""

    def send(self, sink, index, state, *, msg=0, age=0):
        packet = {"print": {"command": "push_status", "job_id": 12, "gcode_file": "synthetic-file",
                            "gcode_state": state, "msg": msg}}
        receipt = TaskStreamReceipt(sink.session, sink.expected_sha, index, time.time() - age, time.monotonic() - age)
        sink.receive(json.dumps(packet).encode(), receipt)

    def assert_off(self):
        self.assertIsNone(self.service.print_notifications)
        self.assertFalse(self.service.status()["capabilities"]["print_notifications"])
        self.assertEqual(list(self.service.root.glob("print-notifications-*")), [])
        self.auth.assert_not_called()
        self.request.assert_not_called()

    def test_absent_and_explicitly_disabled_do_not_load_provider(self):
        self.assertEqual(self.start(), "")
        self.assert_off()
        self.write_config({"schema_version": 1, "enabled": False})
        self.assertEqual(self.start(), "")
        self.assert_off()

    def test_invalid_opt_in_keeps_native_service_available(self):
        for case in ("permissions", "symlink", "hardlink", "printer", "retargeted", "topic", "environment", "arbitrary_key"):
            with self.subTest(case=case):
                value = self.write_config()
                if case == "permissions":
                    self.config.chmod(0o644)
                elif case in {"symlink", "hardlink"}:
                    other = self.private / "other"
                    self.config.rename(other)
                    if case == "symlink":
                        self.config.symlink_to(other)
                    else:
                        self.config.hardlink_to(other)
                    self.addCleanup(other.unlink, missing_ok=True)
                elif case == "printer":
                    value["printer_serial_sha256"] = "b" * 64
                    self.write_config(value)
                elif case == "topic":
                    value["apns"]["topic"] = "org.synthetic.Other"
                    self.write_config(value)
                elif case == "environment":
                    value["apns"]["environment"] = "invalid"
                    self.write_config(value)
                elif case == "arbitrary_key":
                    value["apns"]["key_path"] = "/synthetic/elsewhere"
                    self.write_config(value)
                expected = "SYNTHETICREPLACEMENT" if case == "retargeted" else None
                self.assertEqual(self.start(expected_serial=expected), "native_print_notifications_unavailable\n")
                self.assert_off()
                self.assertTrue(self.service.health()["ok"])
                self.config.unlink()

    def test_unavailable_dependencies_and_key_fail_closed(self):
        self.write_config()
        for module in ("httpx", "h2", "cryptography"):
            with self.subTest(module=module), mock.patch.dict("sys.modules", {module: None}), mock.patch(
                "controller.server.notification_runtime.APNsTokenAuthorization.from_private_key"
            ) as auth, contextlib.redirect_stderr(io.StringIO()) as messages:
                start_native_notifications(self.service, self.private, self.serial)
                auth.assert_not_called()
                self.assertIsNone(self.service.print_notifications)
                self.assertEqual(messages.getvalue(), "native_print_notifications_unavailable\n")
        self.assertEqual(self.start(authorize=False), "native_print_notifications_unavailable\n")
        self.assertFalse(self.service.status()["capabilities"]["print_notifications"])
        os.mkfifo(self.key, 0o600)
        self.assertEqual(self.start(authorize=False), "native_print_notifications_unavailable\n")
        self.assertFalse(self.service.status()["capabilities"]["print_notifications"])

    def test_native_stream_alone_drives_paired_registration_and_synthetic_delivery(self):
        self.write_config()
        self.assertEqual(self.start(), "")
        runtime = self.service.print_notifications
        self.assertIsNone(runtime.subscriber)
        self.assertEqual([thread.name for thread in runtime.threads], ["studio-notification-delivery"])
        self.assertEqual(runtime.status()["source_state"], "waiting_for_report")
        self.assertTrue(self.service.status()["capabilities"]["print_notifications"])
        self.auth.assert_called_once_with(self.key, key_id="K" * 10, team_id="T" * 10)
        self.assertTrue(runtime.register(self.installation_id, "a" * 64, True)["configured"])

        sink = NativeReportSink(self.service, self.serial, str(uuid.uuid4()), self.printer_key, notifications=runtime)
        self.send(sink, 1, "RUNNING", msg=1)
        self.assertEqual(runtime.status()["source_state"], "waiting_for_report")
        with self.assertRaises(ValueError):
            self.send(sink, 2, "RUNNING", age=30)
        self.send(sink, 3, "FINISH")
        self.assertEqual(runtime.status()["delivery_counts"], {})
        sink.disconnect()
        self.assertEqual(runtime.status()["source_state"], "disconnected")

        sink = NativeReportSink(self.service, self.serial, str(uuid.uuid4()), self.printer_key, notifications=runtime)
        # The existing outbox guards prior reports and terminal jobs; use a new
        # job identity after the unknown terminal status in the prior stream.
        packet = {"print": {"command": "push_status", "job_id": 13, "gcode_file": "synthetic-file"}}
        for index, state in enumerate(("RUNNING", "FINISH", "FINISH"), 1):
            packet["print"]["gcode_state"] = state
            receipt = TaskStreamReceipt(sink.session, self.printer_key, index, time.time(), time.monotonic())
            sink.receive(json.dumps(packet).encode(), receipt)
        self.assertTrue(self.delivered.wait(4))
        self.request.assert_called_once()
        url, headers, payload = self.request.call_args.args
        self.assertEqual(url, "https://api.sandbox.push.apple.com/3/device/" + "a" * 64)
        self.assertEqual(headers["apns-topic"], "org.polyform.Studio")
        self.assertEqual(json.loads(payload)["studio_event_kind"], "finished")
        self.assertNotIn("synthetic-file", payload.decode())
        self.assertFalse(runtime.status()["delivery_proven"])
        sink.disconnect()
        runtime.close()
        self.assertFalse(any(thread.is_alive() for thread in runtime.threads))

    def test_observer_failure_does_not_retire_native_status(self):
        self.write_config()
        self.start()
        runtime = self.service.print_notifications
        sink = NativeReportSink(self.service, self.serial, str(uuid.uuid4()), self.printer_key, notifications=runtime)
        with mock.patch.object(runtime.outbox, "observe", side_effect=OSError("synthetic")):
            self.send(sink, 1, "RUNNING")
        self.assertEqual(runtime.status()["source_state"], "observation_needs_attention")
        self.send(sink, 2, "PAUSE")
        self.assertEqual(self.service.status()["printer"]["state"], "paused")
        self.request.assert_not_called()
        sink.disconnect()
