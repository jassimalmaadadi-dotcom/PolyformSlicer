"""Synthetic legacy unknown-motion review; no network, UI or actuator calls."""
from email.message import Message
import hashlib
import io
import json
import sqlite3
import unittest
from types import SimpleNamespace
from unittest.mock import patch
import test_controller
import test_lan_print as lan_fixture

from controller.server import motion_resolution as resolution
from controller.server.service import ControllerError, utc
from controller.server.tests import test_motion_service_integration as fixture


class MotionAcknowledgmentTests(unittest.TestCase):
    def setUp(self):
        self.h = fixture.MotionServiceIntegrationTests(methodName="runTest")
        self.h.setUp(); self.addCleanup(self.h.doCleanups)
        self.s = self.h.service
        self.owner = fixture.uid(); self.s.paired_client_id = self.owner
        self.original_intent = self.h.raw("home")
        self.job, _ = self.s.submit(self.original_intent)
        claim = self.s.claim_next(self.h.supervisor.worker_id)
        self.s.mark_running(self.job["id"], claim["claim_token"])
        bound = self.s.motion_binding(self.job["id"])
        response = self.h.response("home", self.job["id"], {"motionContext": json.loads(bound.context_json),
            "printerId": bound.printer_id, "parameters": json.loads(bound.parameters_json)})
        details = response["result"]["motion"]
        details.update(outcome="unknown"); details.pop("afterSnapshotID"); details.pop("observedAt")
        self.s.complete(self.job["id"], claim["claim_token"], "uncertain",
            result={"evidence": "motion_requested", "details": details}, error="motion_outcome_unknown")
        self.original = self.row(); self.binding = self.held()
        self.old_future_intent = self.h.raw("home")
        self.fresh()
        candidate = self.s.lan_print_admission_blocker("a" * 64)["motion_review"]
        self.request = {"schema_version": 1, "acknowledgment_id": fixture.uid(),
            "controller_id": self.s.controller_id, "session_id": self.s.session_id, "client_instance_id": self.owner,
            **{k: candidate[k] for k in ("printer_serial_sha256", "record_sha256", "binding_sha256")},
            "previous_motion_finished": True, "no_motion_pending": True, "no_retry_confirmed": True}

    def row(self):
        return dict(self.s.db.execute("SELECT * FROM jobs WHERE id=?", (self.job["id"],)).fetchone())

    def held(self):
        return dict(self.s.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (self.job["id"],)).fetchone())

    def fresh(self):
        self.h.advance(1); self.h.publish_worker(); self.h.receive()

    def acknowledge(self, **changes):
        return self.s.acknowledge_motion(self.job["id"], json.dumps({**self.request, **changes}).encode())

    def unchanged(self):
        self.assertEqual(self.row(), self.original); self.assertEqual(self.held(), self.binding)
        self.assertEqual(self.h.worker.calls, [])

    def assert_empty(self):
        self.assertEqual(self.s.db.execute("SELECT COUNT(*) FROM job_motion_acknowledgments").fetchone()[0], 0)

    def test_home_regression_exact_receipt_preserves_history_and_requires_future_review(self):
        self.assertEqual(self.s.lan_print_fence("a" * 64), "printer_action_unresolved")
        receipt = self.acknowledge()["resolution"]
        self.assertEqual(set(receipt), set(resolution.RECEIPT_KEYS.split()))
        self.assertEqual(receipt["kind"], "home")
        self.assertNotIn("motion_resolution", self.s.get_job(self.job["id"]))
        self.assertEqual(self.s.get_job(self.job["id"])["state"], "uncertain")
        self.assertEqual(self.s.lan_print_fence("a" * 64), "printer_action_unresolved")
        prior, created = self.s.submit(self.original_intent)
        self.assertFalse(created); self.assertEqual(prior["state"], "uncertain")
        self.assertIsNone(self.s.claim_next(self.h.supervisor.worker_id))
        self.fresh()
        self.assertIsNone(self.s.lan_print_fence("a" * 64))
        self.assertEqual(self.s.lan_print_fence("b" * 64), "printer_action_unresolved")
        with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
            self.s.submit(self.old_future_intent)
        new, created = self.s.submit(self.h.raw("home"))
        self.assertTrue(created); self.assertNotEqual(new["id"], self.job["id"])
        self.assertEqual(self.s.claim_next(self.h.supervisor.worker_id)["job"]["id"], new["id"])
        self.unchanged()

    def test_same_request_idempotent_and_conflicting_request_rejected_append_only(self):
        first = self.acknowledge(); self.h.advance(20)
        self.assertEqual(self.acknowledge(), first)  # Retained original observation, never refreshed.
        for changed in ({"acknowledgment_id": fixture.uid()}, {"record_sha256": "0" * 64},
                        {"client_instance_id": fixture.uid()}):
            with self.assertRaises(ControllerError): self.acknowledge(**changed)
        for sql in ("UPDATE job_motion_acknowledgments SET body=body", "DELETE FROM job_motion_acknowledgments"):
            with self.assertRaisesRegex(sqlite3.IntegrityError, "motion_acknowledgment_immutable"):
                self.s.db.execute(sql)
        self.unchanged()

    def test_current_controller_session_and_known_owner_required(self):
        for key in ("controller_id", "session_id", "client_instance_id"):
            with self.subTest(key=key), self.assertRaisesRegex(ControllerError, "binding_mismatch"):
                self.acknowledge(**{key: fixture.uid()})
        self.s.print_tracking.owner_client_id = fixture.uid()
        with self.assertRaisesRegex(ControllerError, "binding_mismatch"): self.acknowledge()
        self.assert_empty(); self.unchanged()

    def test_exact_request_shape_and_literal_confirmations(self):
        bad = [{**self.request, "extra": True}, {k:v for k,v in self.request.items() if k != "no_motion_pending"},
            {**self.request, "schema_version": True}, {**self.request, "record_sha256": "X" * 64},
            {**self.request, "acknowledgment_id": "bad"}]
        for key in ("previous_motion_finished", "no_motion_pending", "no_retry_confirmed"):
            bad += [{**self.request, key: value} for value in (False, 1, None, "true")]
        for value in bad:
            with self.subTest(value=value), self.assertRaisesRegex(ControllerError, "invalid_motion_acknowledgment"):
                self.s.acknowledge_motion(self.job["id"], json.dumps(value).encode())
        self.assert_empty(); self.unchanged()

    def test_foreign_or_changed_history_binding_and_result_are_rejected(self):
        for key in ("printer_serial_sha256", "record_sha256", "binding_sha256"):
            with self.subTest(key=key), self.assertRaisesRegex(ControllerError, "unavailable"):
                self.acknowledge(**{key: "b" * 64})
        for column, value in (("error", "motion_worker_result_invalid"), ("kind", "print"), ("result", "{}"),
                              ("updated", self.h.wall + 1), ("printer", "other")):
            self.s.db.execute("UPDATE jobs SET " + column + "=? WHERE id=?", (value, self.job["id"]))
            with self.subTest(column=column), self.assertRaisesRegex(ControllerError, "unavailable"):
                self.acknowledge()
            self.s.db.execute("UPDATE jobs SET " + column + "=? WHERE id=?", (self.original[column], self.job["id"]))
        self.s.db.execute("UPDATE job_motion_bindings SET context=? WHERE job=?", (b"{}", self.job["id"]))
        with self.assertRaisesRegex(ControllerError, "unavailable"): self.acknowledge()
        self.s.db.execute("UPDATE job_motion_bindings SET context=? WHERE job=?", (self.binding["context"], self.job["id"]))
        self.assert_empty(); self.unchanged()

    def test_unavailable_stale_busy_upgrading_mismatched_malformed_runtime_fails_closed(self):
        good = self.h.runtime.status()
        bad = [None, {}, {**good, "extra": True}, {**good, "serial_sha256": "b" * 64},
            {**good, "printer_id": "other"}, {**good, "observed_at": utc(self.h.wall - 16)},
            {**good, "observed_at": utc(self.original["updated"])}, {**good, "observed_at": utc(self.h.wall + 1)},
            {**good, "observed_at": "bad"}, {**good, "idle": False}, {**good, "upgrading": True},
            {**good, "idle": 1}, {**good, "revision": True}, {**good, "snapshot_id": "bad"},
            {**good, "actions": {}}, {**good, "home_flags": 99}]
        for value in bad:
            with self.subTest(value=value), patch.object(self.h.runtime, "status", return_value=value):
                with self.assertRaisesRegex(ControllerError, "unavailable"): self.acknowledge()
        self.s.motion_controls = None
        with self.assertRaisesRegex(ControllerError, "unavailable"): self.acknowledge()
        self.s.motion_controls = self.h.runtime
        self.assert_empty(); self.unchanged()

    def test_runtime_independent_of_legacy_ui_selection(self):
        self.s.worker = None
        self.assertIsNone(self.s._motion_status())
        self.assertEqual(self.acknowledge()["resolution"]["job_id"], self.job["id"])
        self.unchanged()

    def test_pending_work_in_claims_service_other_ledgers_or_recovery_fails_closed(self):
        for attr, value in (("claims", {fixture.uid(): ("claim", self.h.now + 10)}),
                            ("device_recovery_in_progress", True), ("reconcile_pending", {"job": fixture.uid()}),
                            ("reconcile_claim", fixture.uid())):
            old = getattr(self.s, attr); setattr(self.s, attr, value)
            with self.subTest(attr=attr), self.assertRaisesRegex(ControllerError, "pending_work"): self.acknowledge()
            setattr(self.s, attr, old)
        for attr, source in (("lan_print", SimpleNamespace(fence_code=lambda: "print_job_in_progress")),
                             ("printer_storage", SimpleNamespace(fence_code=lambda: "printer_action_unresolved")),
                             ("bridge_print", SimpleNamespace(blocking_job=lambda: {"state": "sending"}))):
            setattr(self.s, attr, source)
            with self.subTest(attr=attr), self.assertRaisesRegex(ControllerError, "pending_work"): self.acknowledge()
            setattr(self.s, attr, None)
        other = fixture.uid()
        self.s.db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", (other,"0"*64,"prepare_print","other","{}",None,
            "accepted",self.h.wall,self.h.wall+30,self.h.wall,None,None))
        with self.assertRaisesRegex(ControllerError, "pending_work"): self.acknowledge()
        self.s.db.execute("DELETE FROM jobs WHERE id=?", (other,))
        self.assert_empty(); self.unchanged()

    def test_restart_preserves_receipt_and_never_replays_old_intent(self):
        first = self.acknowledge(); self.s.close()
        self.h.service = self.h.new_service(); self.s = self.h.service
        self.s.paired_client_id = self.owner
        row = self.s.db.execute("SELECT * FROM jobs WHERE id=?", (self.job["id"],)).fetchone()
        self.assertEqual(self.s._motion_resolution(row)["resolved_at"], first["resolution"]["resolved_at"])
        self.assertNotIn("motion_resolution", self.s.get_job(self.job["id"]))
        self.assertIsNone(self.s.claim_next(self.h.supervisor.worker_id))
        with self.assertRaisesRegex(ControllerError, "binding_mismatch"): self.acknowledge()
        self.unchanged()

    def test_post_review_history_tamper_reinstates_fence(self):
        self.acknowledge(); self.fresh()
        self.assertIsNone(self.s.lan_print_fence("a" * 64))
        self.s.db.execute("UPDATE jobs SET updated=updated+0.01 WHERE id=?", (self.job["id"],))
        self.assertEqual(self.s.lan_print_fence("a" * 64), "printer_action_unresolved")
        with self.assertRaisesRegex(ControllerError, "binding_mismatch"): self.acknowledge()

    def test_corrupt_receipt_index_metadata_never_lifts_fence(self):
        self.acknowledge(); self.fresh()
        self.s.db.execute("DROP TRIGGER motion_acknowledgment_no_update")  # Simulate storage corruption only.
        saved = dict(self.s.db.execute("SELECT * FROM job_motion_acknowledgments").fetchone())
        for column, changed in (("acknowledgment", fixture.uid()), ("request_sha", "0" * 64)):
            self.s.db.execute("UPDATE job_motion_acknowledgments SET " + column + "=?", (changed,))
            with self.subTest(column=column):
                self.assertEqual(self.s.lan_print_fence("a" * 64), "printer_action_unresolved")
            self.s.db.execute("UPDATE job_motion_acknowledgments SET " + column + "=?", (saved[column],))
        self.unchanged()

    def test_status_advertises_only_valid_bound_unknown_motion_review(self):
        self.s.lan_print = SimpleNamespace(status=lambda: {"enabled": True, "printer_serial_sha256": "a" * 64},
            fence_code=lambda: None)
        block = self.s.status()["lan_print"]["admission_blocker"]
        self.assertEqual(set(block["motion_review"]), set("job_id kind created_at printer_serial_sha256 record_sha256 binding_sha256".split()))
        self.assertEqual(block["code"], "printer_action_unresolved")
        self.s.db.execute("UPDATE jobs SET error='motion_worker_result_invalid' WHERE id=?", (self.job["id"],))
        self.assertEqual(self.s.status()["lan_print"]["admission_blocker"], {"code": "printer_action_unresolved"})
        self.s.db.execute("UPDATE jobs SET error=? WHERE id=?", (self.original["error"], self.job["id"]))
        self.unchanged()

    def test_diagnostics_and_submit_block_before_upload_and_prego_rechecks_guard(self):
        from controller.server.lan_print import LanPrintJobs, LanPrintError
        data = test_controller.package(); artifact = fixture.uid(); pin = hashlib.sha256(data).hexdigest()
        self.s.upload(artifact, pin, len(data), io.BytesIO(data))
        link = lan_fixture.FakeLink()
        jobs = LanPrintJobs(self.s.root / "synthetic-lan.sqlite3", link, enabled=True,
            artifact_lookup=self.s.lan_print_artifact, controller_id=self.s.controller_id, session_id=self.s.session_id,
            fence=lambda: self.s.lan_print_fence("a" * 64), printer_serial_sha256="a" * 64,
            wall=lambda: self.h.wall, clock=lambda: self.h.now)
        self.addCleanup(jobs.close); self.s.lan_print = jobs
        body = lan_fixture.request(controller_id=self.s.controller_id, session_id=self.s.session_id,
            artifact_id=artifact, artifact_sha256=pin, artifact_byte_count=len(data))
        self.assertEqual(self.s.status()["lan_print"]["admission_blocker"]["code"], "printer_action_unresolved")
        with self.assertRaisesRegex(LanPrintError, "printer_action_unresolved"): jobs.submit(body)
        self.assertEqual(link.sent, [])
        self.acknowledge(); self.fresh()
        self.assertIsNone(self.s.status()["lan_print"]["admission_blocker"])
        jobs.submit(body)
        self.assertEqual(len(link.commands("start")), 1)
        # Reinstating the source fence before helper readiness must still stop
        # the final go, even though upload admission previously passed.
        self.s.db.execute("UPDATE jobs SET updated=updated+0.01 WHERE id=?", (self.job["id"],))
        jobs.handle_event({"event": "ready", "job_id": body["job_id"], "token": lan_fixture.TOKEN,
            "printer_file": "studio-synthetic.3mf", "report_age_ms": 1}, 1)
        self.assertEqual(link.commands("send"), [])
        self.assertEqual(jobs.get(body["job_id"])["error"], "printer_action_unresolved")
        self.assertEqual(self.h.worker.calls, [])

    def test_task_control_ledger_and_external_lock_order_are_guarded(self):
        def external_read():
            self.assertFalse(self.s.lock._is_owned())
            return None
        self.s.lan_print = SimpleNamespace(fence_code=external_read)
        self.s.bridge_print = SimpleNamespace(blocking_job=external_read)
        self.s.printer_storage = SimpleNamespace(fence_code=external_read)
        self.s.db.execute("CREATE TABLE task_control_requests(id TEXT,state TEXT)")
        for state in ("accepted", "running", "uncertain"):
            self.s.db.execute("INSERT INTO task_control_requests VALUES(?,?)", (fixture.uid(), state))
            with self.subTest(state=state), self.assertRaisesRegex(ControllerError, "pending_work"):
                self.acknowledge()
            self.s.db.execute("DELETE FROM task_control_requests")
        self.acknowledge(); self.unchanged()

    def test_jog_unknown_has_separate_bound_receipt(self):
        self.acknowledge(); self.fresh()
        job, _ = self.s.submit(self.h.raw("jog"))
        claim = self.s.claim_next(self.h.supervisor.worker_id)
        self.s.mark_running(job["id"], claim["claim_token"])
        bound = self.s.motion_binding(job["id"])
        response = self.h.response("jog", job["id"], {"motionContext": json.loads(bound.context_json),
            "printerId": bound.printer_id, "parameters": json.loads(bound.parameters_json)})
        details = response["result"]["motion"]
        details.update(outcome="unknown"); details.pop("afterSnapshotID"); details.pop("observedAt")
        self.s.complete(job["id"], claim["claim_token"], "uncertain",
            result={"evidence": "motion_requested", "details": details}, error="motion_outcome_unknown")
        self.fresh()
        candidate = self.s.lan_print_admission_blocker("a" * 64)["motion_review"]
        request = {**self.request, "acknowledgment_id": fixture.uid(),
            **{k:candidate[k] for k in ("printer_serial_sha256", "record_sha256", "binding_sha256")}}
        receipt = self.s.acknowledge_motion(job["id"], json.dumps(request).encode())["resolution"]
        self.assertEqual((receipt["job_id"], receipt["kind"]), (job["id"], "jog"))
        self.assertEqual(self.s.db.execute("SELECT COUNT(*) FROM job_motion_acknowledgments").fetchone()[0], 2)
        self.unchanged()

    def test_http_route_authentication_and_exact_response_without_network(self):
        from controller.server.http_server import ControllerHandler
        def dispatch(*, authenticated=True, content_type="application/json"):
            raw = json.dumps(self.request).encode()
            handler = ControllerHandler.__new__(ControllerHandler)
            handler.command = "POST"; handler.path = "/v1/jobs/" + self.job["id"] + "/motion-acknowledgment"
            handler.server = SimpleNamespace(service=self.s, token="synthetic-token")
            handler.headers = Message()
            handler.headers["Content-Length"] = str(len(raw)); handler.headers["Content-Type"] = content_type
            if authenticated: handler.headers["Authorization"] = "Bearer synthetic-token"
            handler.rfile = io.BytesIO(raw)
            replies = []; handler.respond = lambda code, body: replies.append((code, body))
            handler.dispatch()
            return replies[0], handler.rfile.tell()
        self.assertEqual(dispatch(authenticated=False), ((401, {"error": {"code": "unauthorized", "message": "Request rejected."}}), 0))
        self.assertEqual(dispatch(content_type="text/plain")[0][0], 415)
        self.assert_empty()
        (code, body), read = dispatch()
        self.assertEqual(code, 200); self.assertGreater(read, 0)
        self.assertEqual(set(body), {"resolution"}); self.assertEqual(set(body["resolution"]), set(resolution.RECEIPT_KEYS.split()))
        self.assertEqual(dispatch()[0], (200, body)); self.unchanged()


if __name__ == "__main__": unittest.main()
