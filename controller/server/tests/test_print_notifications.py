"""Isolated notification ledger and APNs contract checks; no network/credentials."""
import base64
import json
import os
from pathlib import Path
import tempfile
import unittest
import uuid

from controller.server.print_notifications import (
    APNsProvider, APNsTokenAuthorization, NotificationError, PrintNotifications,
    PrintObservation, PushResult, http2_request, NotificationReportSink,
)
from controller.server.task_observation import TaskStreamReceipt

PRINTER = "a" * 64
JOB = "b" * 64
INSTALLATION = "11111111-1111-4111-8111-111111111111"
TOKEN = "d" * 64


class FakeProvider:
    def __init__(self):
        self.calls = []
        self.result = PushResult("accepted")

    def send(self, *args):
        self.calls.append(args)
        if isinstance(self.result, Exception):
            raise self.result
        return self.result


class NotificationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get("STUDIO_TEST_TMP"))
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / "push.sqlite3"
        self.clock = 1000.0
        self.provider = FakeProvider()
        self.service = self.make()
        self.addCleanup(lambda: self.service.close())

    def make(self):
        return PrintNotifications(self.path, printer_key=PRINTER, provider=self.provider, wall=lambda: self.clock)

    def observe(self, state, job=JOB, **options):
        return self.service.observe(PrintObservation(PRINTER, job, state, **options))

    def register(self):
        return self.service.register(INSTALLATION, TOKEN, True)

    def test_one_completion_is_persisted_before_delivery_and_never_reannounced(self):
        self.register()
        self.assertEqual(self.observe("RUNNING"), [])
        events = self.observe("FINISH")
        self.assertEqual(len(events), 1)
        self.assertEqual(self.provider.calls, [], "Status ingestion cannot send inline")
        self.assertEqual(self.service.deliver_pending(), 1)
        self.assertEqual(self.provider.calls[0][1:3], (events[0], "finished"))
        self.assertEqual(self.service.status()["delivery_counts"], {"accepted": 1})
        self.assertFalse(self.service.status()["delivery_proven"])
        self.service.close(); self.service = self.make()
        self.assertEqual(self.observe("FINISH"), [])
        self.assertEqual(self.service.deliver_pending(), 0)
        self.assertEqual(len(self.provider.calls), 1)

    def test_old_terminal_and_different_jobs_are_not_mixed(self):
        self.register()
        self.assertEqual(self.observe("FINISH"), [])
        other = "c" * 64
        self.observe("RUNNING", other)
        self.assertEqual(self.observe("FINISH"), [])
        self.assertEqual(len(self.observe("FAILED", other)), 1)
        self.service.deliver_pending()
        self.assertEqual(self.provider.calls[0][2], "failed")

    def test_pause_runout_and_resume_transitions(self):
        self.register()
        self.assertEqual(self.observe("PAUSE"), [], "An initial paused snapshot is only a baseline")
        self.observe("RUNNING")
        self.assertEqual(len(self.observe("PAUSE")), 1)
        self.assertEqual(self.observe("PAUSE"), [])
        self.assertEqual(len(self.observe("PAUSE", runout=True)), 1)
        self.assertEqual(self.observe("PAUSE", runout=True), [])
        self.observe("RUNNING")
        self.assertEqual(len(self.observe("PAUSE")), 1)

    def test_disabled_or_new_subscription_never_gets_historical_alerts(self):
        self.observe("RUNNING"); self.observe("FINISH")
        self.register()
        self.assertEqual(self.service.deliver_pending(), 0)
        self.observe("RUNNING", "c" * 64); self.observe("FINISH", "c" * 64)
        self.service.unregister(INSTALLATION)
        self.register()
        self.assertEqual(self.service.deliver_pending(), 0)
        self.assertEqual(self.service.status()["delivery_counts"], {"cancelled": 1})

    def test_timeout_and_restart_during_send_remain_uncertain(self):
        self.register(); self.observe("RUNNING"); self.observe("FINISH")
        self.provider.result = TimeoutError("untrusted error with credentials must never be logged")
        self.assertEqual(self.service.deliver_pending(), 1)
        self.assertEqual(self.service.deliver_pending(), 0)
        self.assertEqual(self.service.status()["delivery_counts"], {"uncertain": 1})
        self.observe("RUNNING", "c" * 64); self.observe("FINISH", "c" * 64)
        self.service.db.execute("UPDATE push_deliveries SET state='sending' WHERE state='pending'")
        self.service.close(); self.service = self.make()
        self.assertEqual(self.service.status()["delivery_counts"], {"uncertain": 2})
        self.assertEqual(self.service.deliver_pending(), 0)

    def test_rejected_retry_is_bounded_and_expired_alerts_are_retained(self):
        self.register(); self.observe("RUNNING"); self.observe("FINISH")
        self.provider.result = PushResult("retry_later", 15)
        self.assertEqual(self.service.deliver_pending(), 1)
        self.assertEqual(self.service.deliver_pending(), 0)
        self.clock += 15; self.assertEqual(self.service.deliver_pending(), 1)
        self.clock += 15; self.assertEqual(self.service.deliver_pending(), 1)
        self.clock += 15; self.assertEqual(self.service.deliver_pending(), 0)
        self.assertEqual(self.service.status()["delivery_counts"], {"rejected": 1})
        self.observe("RUNNING", "c" * 64); self.observe("FINISH", "c" * 64)
        self.clock += 301
        self.assertEqual(self.service.deliver_pending(), 0)
        self.assertEqual(self.service.status()["delivery_counts"], {"rejected": 1, "expired": 1})

    def test_invalid_registration_observation_and_private_database(self):
        for identifier, token, enabled in [("bad", TOKEN, True), (INSTALLATION, "secret path", True), (INSTALLATION, TOKEN, 1)]:
            with self.assertRaises(NotificationError):
                self.service.register(identifier, token, enabled)
        for value in [PrintObservation("e" * 64, JOB, "FINISH"), PrintObservation(PRINTER, "Benchy", "FINISH"),
                      PrintObservation(PRINTER, JOB, "UNKNOWN"), {}]:
            with self.assertRaises(NotificationError): self.service.observe(value)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)

    def test_verified_stream_does_not_finish_a_job_from_an_unidentified_delta(self):
        self.register()
        session = str(uuid.uuid4())
        sink = NotificationReportSink(self.service, session_id=session, serial_sha256=PRINTER,
                                      wall=lambda: self.clock, clock=lambda: self.clock)
        def consume(sequence, fields):
            data = json.dumps({"print": {"command": "push_status", "msg": 1, **fields}}).encode()
            return sink.receive(data, TaskStreamReceipt(session, PRINTER, sequence, self.clock, self.clock))
        identity = {"job_id": 15, "task_id": "0", "gcode_file": "opaque-job-name"}
        self.assertTrue(consume(1, {**identity, "gcode_state": "RUNNING"}))
        self.assertFalse(consume(2, {"gcode_state": "FINISH"}))
        self.assertEqual(self.service.deliver_pending(), 0)
        self.assertTrue(consume(3, {**identity, "gcode_state": "FINISH"}))
        self.assertEqual(self.service.deliver_pending(), 1)
        self.assertFalse(consume(3, {**identity, "gcode_state": "RUNNING"}), "Replayed receipt closes the stream")
        self.assertTrue(sink.closed)

    def test_zero_task_ids_require_a_unique_upload_and_stale_receipts_close(self):
        self.register()
        session = str(uuid.uuid4())
        sink = NotificationReportSink(self.service, session_id=session, serial_sha256=PRINTER,
                                      wall=lambda: self.clock, clock=lambda: self.clock)
        def data(file, state):
            return json.dumps({"print": {"command": "push_status", "job_id": 0, "task_id": "0", "gcode_file": file, "gcode_state": state}}).encode()
        self.assertFalse(sink.receive(data("Benchy", "RUNNING"), TaskStreamReceipt(session, PRINTER, 1, self.clock, self.clock)))
        file = "native-11111111-1111-4111-8111-111111111111.gcode.3mf"
        self.assertTrue(sink.receive(data(file, "RUNNING"), TaskStreamReceipt(session, PRINTER, 2, self.clock, self.clock)))
        self.assertTrue(sink.receive(data(file, "FINISH"), TaskStreamReceipt(session, PRINTER, 3, self.clock, self.clock)))
        self.assertEqual(self.service.deliver_pending(), 1)
        self.assertFalse(sink.receive(data(file, "FINISH"), TaskStreamReceipt(session, PRINTER, 4, self.clock - 16, self.clock - 16)))
        self.assertTrue(sink.closed)


class APNsTests(unittest.TestCase):
    def test_http2_request_contract_and_response_classes(self):
        calls = []
        response = [200, {}, b""]
        def request(*args):
            calls.append(args)
            return tuple(response)
        provider = APNsProvider(topic="org.polyform.Studio", environment="development",
                                authorization=lambda: "synthetic-provider-token", request=request)
        event = str(uuid.uuid4())
        self.assertEqual(provider.send(TOKEN, event, "finished", 1300), PushResult("accepted"))
        url, headers, body = calls[0]
        self.assertTrue(url.startswith("https://api.sandbox.push.apple.com/3/device/"))
        self.assertEqual(headers["apns-id"], event)
        self.assertEqual(headers["apns-topic"], "org.polyform.Studio")
        self.assertEqual(headers["apns-push-type"], "alert")
        self.assertEqual(json.loads(body)["studio_event_id"], event)
        self.assertNotIn(JOB, body.decode())
        for status, reason, expected in [(410, "Unregistered", "invalid_token"), (400, "BadDeviceToken", "invalid_token"),
                                         (403, "Forbidden", "rejected"), (429, "TooManyRequests", "retry_later"),
                                         (503, "Shutdown", "retry_later")]:
            response[:] = [status, {"retry-after": "30"}, json.dumps({"reason": reason}).encode()]
            self.assertEqual(provider.send(TOKEN, event, "failed", 1300).state, expected)

    def test_provider_token_format_cache_rotation_and_clock_rollback(self):
        now = [1000]
        signed = []
        def sign(value):
            signed.append(value)
            return b"s" * 64
        auth = APNsTokenAuthorization(key_id="K" * 10, team_id="T" * 10, sign=sign, wall=lambda: now[0])
        first = auth()
        header, claims, signature = first.split(".")
        decode = lambda value: json.loads(base64.urlsafe_b64decode(value + "=" * (-len(value) % 4)))
        self.assertEqual(decode(header), {"alg": "ES256", "kid": "K" * 10})
        self.assertEqual(decode(claims), {"iss": "T" * 10, "iat": 1000})
        now[0] += 1199; self.assertEqual(auth(), first); self.assertEqual(len(signed), 1)
        now[0] += 1; self.assertNotEqual(auth(), first)
        now[0] = 900; self.assertEqual(decode(auth().split(".")[1])["iat"], 900)
        with self.assertRaises(NotificationError):
            http2_request("https://example.com/3/device/" + TOKEN, {}, b"{}")


if __name__ == "__main__":
    unittest.main()
