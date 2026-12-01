"""Explicit startup with in-process reports and fake APNs; never a live helper."""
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

from controller.server.notification_runtime import NotificationRuntime, prepare_notification_runtime
from controller.server.print_notifications import PrintNotifications, NotificationError, PushResult
from controller.server.task_observation import TaskStreamReceipt


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get("STUDIO_TEST_TMP"))
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def test_runtime_only_starts_when_requested_and_stops_both_workers(self):
        delivered = threading.Event()
        class Provider:
            def send(self, *args):
                delivered.set()
                return PushResult("accepted")
        class Subscriber:
            serial_hash = "a" * 64
            calls = 0
            def run_once(self, factory, *, cancel):
                self.calls += 1
                session = str(uuid.uuid4())
                sink = factory(session, self.serial_hash)
                for index, state in enumerate(("RUNNING", "FINISH"), 1):
                    raw = json.dumps({"print": {"command": "push_status", "job_id": 12, "gcode_file": "test-file", "gcode_state": state}}).encode()
                    sink.receive(raw, TaskStreamReceipt(session, self.serial_hash, index, time.time(), time.monotonic()))
                cancel.wait(5)
                sink.disconnect()
        outbox = PrintNotifications(self.root / "push.sqlite3", printer_key="a" * 64, provider=Provider())
        outbox.register("11111111-1111-4111-8111-111111111111", "b" * 64, True)
        subscriber = Subscriber()
        runtime = NotificationRuntime(outbox, subscriber)
        self.addCleanup(runtime.close)
        self.assertEqual(subscriber.calls, 0)
        runtime.start()
        self.assertTrue(delivered.wait(4))
        runtime.close()
        self.assertFalse(any(thread.is_alive() for thread in runtime.threads))
        self.assertEqual(subscriber.calls, 1)

    def test_config_requires_explicit_enable_private_file_and_selected_printer(self):
        config = self.root / "notifications.json"
        config.write_text(json.dumps({"schema_version": 1, "enabled": False, "subscriber": {}, "apns": {}}))
        config.chmod(0o600)
        service = SimpleNamespace(root=self.root)
        with mock.patch("controller.server.notification_runtime.MacReportSubscriber") as subscriber:
            with self.assertRaises(NotificationError): prepare_notification_runtime(service, config)
            subscriber.assert_not_called()
            config.chmod(0o644)
            with self.assertRaises(NotificationError): prepare_notification_runtime(service, config)
            subscriber.assert_not_called()

    def test_preparing_valid_config_neither_starts_subscriber_nor_sends_push(self):
        config = self.root / "notifications.json"
        config.write_text(json.dumps({"schema_version": 1, "enabled": True,
            "subscriber": {"executable": "/synthetic/helper", "executable_sha256": "a" * 64, "host": "192.168.1.20", "serial": "SYNTHETIC0001"},
            "apns": {"topic": "org.polyform.Studio", "environment": "development", "key_id": "K" * 10, "team_id": "T" * 10, "key_path": "/synthetic/key"}}))
        config.chmod(0o600)
        with mock.patch("controller.server.notification_runtime.MacReportSubscriber") as source, \
             mock.patch("controller.server.notification_runtime.APNsTokenAuthorization.from_private_key", return_value=lambda: "synthetic") as auth, \
             mock.patch.dict("sys.modules", {"httpx": SimpleNamespace(), "h2": SimpleNamespace(), "cryptography": SimpleNamespace()}):
            source.return_value.serial_hash = "a" * 64
            with self.assertRaises(NotificationError):
                prepare_notification_runtime(SimpleNamespace(root=self.root), config, expected_serial="DIFFERENT")
            source.assert_not_called(); auth.assert_not_called()
            runtime = prepare_notification_runtime(SimpleNamespace(root=self.root), config, expected_serial="SYNTHETIC0001")
            self.addCleanup(runtime.close)
            source.return_value.run_once.assert_not_called()
            self.assertEqual(runtime.threads, [])
            source.return_value._verify.assert_called_once()
