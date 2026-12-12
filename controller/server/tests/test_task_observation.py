"""Offline trusted-stream receipts; no sockets, credentials or worker input."""
import contextlib
from dataclasses import replace
import hashlib
import io
import json
import unittest
import uuid

import test_controller
from controller.server.service import utc
from controller.server.task_controls import IDENTITY, TaskControls
from controller.server.task_observation import MAX_REPORT_BYTES, TaskObservationProvider, TaskStreamReceipt


class TaskObservationTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.serial = hashlib.sha256(b"SYNTHETIC").hexdigest()
        self.session = str(uuid.uuid4())
        self.client = str(uuid.uuid4())
        self.calls = []
        self.controls = self.sink(self.session)
        self.provider = TaskObservationProvider(self.controls, session_id=self.session,
                                                verified_serial_sha256=self.serial)
        self.sequence = 0

    def sink(self, session):
        def no_input(request):
            self.calls.append(request)
            raise AssertionError("This fixture must never receive worker input")
        return TaskControls(self.service, client_id=self.client, printer_id="synthetic-printer",
                            serial_sha256=self.serial, adapter_session_id=session, adapter=no_input)

    def receipt(self, **changes):
        self.sequence += 1
        return replace(TaskStreamReceipt(self.session, self.serial, self.sequence,
                       self.clock.wall_time, self.clock.monotonic), **changes)

    def report(self, **changes):
        value = {"command": "push_status", "msg": 0, "job_id": 2**63 - 1,
                 "task_id": "opaque-task-A", "gcode_file": "same-file.gcode.3mf", "gcode_state": "RUNNING"}
        value.update(changes)
        return json.dumps({"print": value}).encode()

    def send(self, payload=None, receipt=None):
        return self.provider.receive(self.report() if payload is None else payload,
                                     self.receipt() if receipt is None else receipt)

    def current(self):
        status = self.controls.status()
        return status["task"] if status else None

    def request(self, action="pause"):
        task = self.current()
        return json.dumps({"schema_version": 1, "id": str(uuid.uuid4()),
            "controller_id": self.controller_id, "session_id": self.service.session_id,
            "client_instance_id": self.client, "action": action,
            "task": {key: task[key] for key in IDENTITY}, "confirmed_at": utc(self.clock.wall_time),
            "stop_confirmed": action == "stop"}).encode()

    def test_construction_does_not_install_or_invoke_adapter(self):
        self.assertIsNone(self.service.task_controls)
        self.assertIsNone(self.current())
        self.assertEqual(self.calls, [])
        self.assertTrue(self.send())
        self.assertIsNone(self.service.task_controls)
        self.assertEqual(self.calls, [])

    def test_complete_message_preserves_int64_and_exact_target(self):
        self.assertTrue(self.send())
        task = self.current()
        self.assertEqual(task["job_id"], "9223372036854775807")
        self.assertEqual(task["task_id"], "opaque-task-A")
        self.assertEqual(task["adapter_session_id"], self.session)
        self.assertEqual(task["serial_sha256"], self.serial)
        self.assertEqual(task["filename"], "same-file.gcode.3mf")

    def test_job_string_normalizes_without_float_and_task_only_is_supported(self):
        self.assertTrue(self.send(self.report(job_id="00042")))
        self.assertEqual(self.current()["job_id"], "42")
        report = json.loads(self.report()); del report["print"]["job_id"]
        self.assertTrue(self.send(json.dumps(report).encode()))
        self.assertIsNone(self.current()["job_id"])
        self.assertEqual(self.current()["task_id"], "opaque-task-A")

    def test_complete_delta_and_missing_msg_full_preserve_source_semantics(self):
        self.assertTrue(self.send(self.report(msg=1)))
        report = json.loads(self.report()); del report["print"]["msg"]
        self.assertTrue(self.send(json.dumps(report).encode()))

    def test_invalid_present_id_retires_even_when_other_id_is_valid(self):
        for key, values in [("job_id", [0, -1, 2**63, 1.0, True, None, "1e3", "bad"]),
                            ("task_id", [None, "", "0", "-1", "unknown", "null", "none", "NaN", "Infinity", "001"])]:
            for value in values:
                with self.subTest(key=key, value=value):
                    self.assertTrue(self.send())
                    self.assertFalse(self.send(self.report(**{key: value})))
                    self.assertIsNone(self.current())

    def test_unchanged_partial_delta_does_not_renew_and_changed_delta_retires(self):
        self.assertTrue(self.send()); original = self.current()
        self.clock.tick(10)
        self.assertFalse(self.send(b'{"print":{"command":"push_status","msg":1,"gcode_state":"RUNNING"}}'))
        self.assertEqual(self.current(), original)
        self.clock.tick(5)
        self.assertIsNone(self.current())
        self.assertFalse(self.provider.expire())
        self.assertTrue(self.send())
        self.assertFalse(self.send(b'{"print":{"command":"push_status","msg":1,"gcode_state":"PAUSE"}}'))
        self.assertIsNone(self.current())

    def test_partial_full_cannot_merge_previous_identity(self):
        self.assertTrue(self.send())
        self.assertFalse(self.send(b'{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING"}}'))
        self.assertIsNone(self.current())
        self.assertFalse(self.send(b'{"print":{"command":"push_status","msg":1,"job_id":42,"gcode_file":"same-file.gcode.3mf"}}'))
        self.assertIsNone(self.current())

    def test_unrelated_traffic_cannot_renew_observation(self):
        self.assertTrue(self.send()); original = self.current()
        self.clock.tick(14)
        for payload in [b'{"info":{"command":"get_version"}}',
                        b'{"print":{"command":"push_status","msg":1,"mc_percent":43}}']:
            self.assertFalse(self.send(payload)); self.assertEqual(self.current(), original)
        self.clock.tick(1)
        self.assertIsNone(self.current())

    def test_duplicate_receipt_cannot_renew_and_changed_reuse_seals_stream(self):
        payload, receipt = self.report(), self.receipt()
        self.assertTrue(self.send(payload, receipt)); original = self.current()
        self.clock.tick(10)
        self.assertFalse(self.send(payload, receipt)); self.assertEqual(self.current(), original)
        self.assertFalse(self.send(self.report(task_id="other-task"), receipt))
        self.assertIsNone(self.current())
        self.assertFalse(self.send())
        self.assertEqual(self.provider.last_result, "stream_closed")

    def test_stale_original_receipt_cannot_be_restamped_or_replayed(self):
        payload, receipt = self.report(), self.receipt()
        self.clock.tick(15)
        self.assertFalse(self.send(payload, receipt)); self.assertIsNone(self.current())
        restamped = replace(receipt, received_at=self.clock.wall_time, received_uptime=self.clock.monotonic)
        self.assertFalse(self.send(payload, restamped))
        self.assertEqual(self.provider.last_result, "receipt_reused_with_changes")

    def test_old_sequence_or_receipt_clock_rollback_retires_and_seals(self):
        self.assertTrue(self.send())
        self.clock.tick(2)
        self.assertTrue(self.send())
        self.assertFalse(self.send(receipt=self.receipt(sequence=1)))
        self.assertIsNone(self.current()); self.assertFalse(self.send())

    def test_nonfinite_future_and_incoherent_clocks_cannot_publish(self):
        for changes in [{"received_at": float("nan")}, {"received_uptime": float("inf")},
                        {"received_at": self.clock.wall_time + 1}, {"received_uptime": 1},
                        {"received_at": True}, {"received_uptime": -1}]:
            with self.subTest(changes=changes):
                # Each invalid clock is a separate trusted stream generation.
                session = str(uuid.uuid4()); controls = self.sink(session)
                provider = TaskObservationProvider(controls, session_id=session, verified_serial_sha256=self.serial)
                receipt = replace(self.receipt(session_id=session), **changes)
                self.assertFalse(provider.receive(self.report(), receipt)); self.assertIsNone(controls.status())
        self.clock.tick(10)
        receipt = self.receipt(received_at=self.clock.wall_time, received_uptime=0)
        self.assertFalse(self.send(receipt=receipt))

    def test_live_clock_rollback_expires_existing_observation(self):
        self.assertTrue(self.send())
        self.clock.wall_time -= 1
        self.assertFalse(self.provider.expire()); self.assertIsNone(self.current())

    def test_queued_receipt_uses_original_expiry_not_delivery_time(self):
        receipt = self.receipt()
        self.clock.tick(5)
        self.assertTrue(self.send(receipt=receipt))
        self.assertEqual(self.current()["observed_at"], utc(receipt.received_at))
        self.clock.tick(9)
        self.assertIsNotNone(self.current())
        self.clock.tick(1)
        self.assertIsNone(self.current())

    def test_monotonic_receipt_rollback_retires_existing_task(self):
        self.assertTrue(self.send())
        self.clock.tick(3)
        self.assertTrue(self.send())
        self.assertFalse(self.send(receipt=self.receipt(received_uptime=2)))
        self.assertIsNone(self.current())
        self.assertEqual(self.provider.last_result, "receipt_order_changed")

    def test_control_characters_and_contract_filename_limit_fail_closed(self):
        for field, value in [("task_id", "task\u0085other"), ("gcode_file", "file\u200b.gcode"),
                             ("gcode_file", "x" * 257), ("gcode_state", "running")]:
            with self.subTest(field=field):
                self.assertTrue(self.send())
                self.assertFalse(self.send(self.report(**{field: value})))
                self.assertIsNone(self.current())

    def test_wrong_serial_and_session_retire_and_cannot_rearm(self):
        for field, value in [("serial_sha256", "b" * 64), ("session_id", str(uuid.uuid4()))]:
            with self.subTest(field=field):
                session = str(uuid.uuid4()); controls = self.sink(session)
                provider = TaskObservationProvider(controls, session_id=session, verified_serial_sha256=self.serial)
                receipt = self.receipt(session_id=session)
                self.assertTrue(provider.receive(self.report(), receipt))
                self.assertFalse(provider.receive(self.report(), replace(receipt, sequence=receipt.sequence+1, **{field:value})))
                self.assertIsNone(controls.status())
                self.assertFalse(provider.receive(self.report(), self.receipt(session_id=session)))

    def test_same_filename_new_task_prevents_accepted_old_control_before_input(self):
        self.assertTrue(self.send())
        control, _ = self.controls.submit(self.request())
        self.clock.tick(1)
        self.assertTrue(self.send(self.report(task_id="opaque-task-B", job_id=52)))
        self.assertEqual(self.current()["filename"], "same-file.gcode.3mf")
        result = self.controls.execute_next()
        self.assertEqual(result["state"], "failed")
        self.assertEqual(result["error"], "task_changed")
        self.assertIsNone(result["input_started_at"])
        self.assertEqual(self.calls, [])

    def test_disconnect_requires_new_binding_and_old_callbacks_cannot_rearm(self):
        self.assertTrue(self.send()); old_target = self.current()
        control, _ = self.controls.submit(self.request())
        self.provider.disconnect()
        self.assertFalse(self.send()); self.assertIsNone(self.current())
        result = self.controls.execute_next()
        self.assertEqual(result["state"], "failed"); self.assertIsNone(result["input_started_at"])
        session = str(uuid.uuid4()); controls = self.sink(session)
        provider = TaskObservationProvider(controls, session_id=session, verified_serial_sha256=self.serial)
        self.assertTrue(provider.receive(self.report(), self.receipt(session_id=session)))
        self.assertNotEqual(controls.status()["task"]["adapter_session_id"], old_target["adapter_session_id"])
        self.assertFalse(self.send()); self.assertIsNotNone(controls.status())
        self.assertEqual(self.calls, [])

    def test_binding_constructor_rejects_mismatch_without_exposing_values(self):
        for kwargs in [dict(session_id=str(uuid.uuid4()), verified_serial_sha256=self.serial),
                       dict(session_id=self.session, verified_serial_sha256="secret-not-a-digest")]:
            with self.assertRaisesRegex(ValueError, "^task_observation_binding_invalid$"):
                TaskObservationProvider(self.controls, **kwargs)

    def test_same_sink_cannot_attach_again_to_reset_receipt_history(self):
        self.assertTrue(self.send())
        self.provider.disconnect()
        with self.assertRaisesRegex(ValueError, "^task_observation_binding_already_used$"):
            TaskObservationProvider(self.controls, session_id=self.session, verified_serial_sha256=self.serial)
        self.assertIsNone(self.current())
        self.assertFalse(self.send())

    def test_malformed_duplicate_oversized_or_http_dictionary_reports_are_sanitized(self):
        secret = "synthetic-token-must-not-be-logged"
        outputs = io.StringIO()
        payloads = [b'{"print":{"command":"push_status","job_id":1,"job_id":2}}',
                    b'{"print":{"command":"push_status","msg":true}}',
                    ('{"token":"'+secret+'", malformed').encode(), b'NaN', b'[]',
                    b'x'*(MAX_REPORT_BYTES+1), {"print": {"token": secret}}]
        with contextlib.redirect_stdout(outputs), contextlib.redirect_stderr(outputs):
            for payload in payloads:
                self.assertTrue(self.send())
                self.assertFalse(self.send(payload)); self.assertIsNone(self.current())
                self.assertNotIn(secret, self.provider.last_result)
        self.assertEqual(outputs.getvalue(), "")
        self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()
