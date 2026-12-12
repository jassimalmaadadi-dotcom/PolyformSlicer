"""Synthetic unclaimed queue receipts. No genuine helper, config or printer access."""
import copy
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import sqlite3
import ssl
import subprocess
import threading
import unittest
import uuid

from controller.server.service import ControllerService, utc
from controller.server.http_server import ControllerHTTPServer
import test_controller
from test_guarded_dispatch import GuardedFixture


class NoDispatchProofTests(GuardedFixture, test_controller.ControllerFixture, unittest.TestCase):
    def admitted(self):
        self.issue(); self.submit()
        self.original_binding, dispatched = self.record()
        self.assertIsNone(dispatched)
        self.original_row = dict(self.service.db.execute("SELECT * FROM jobs WHERE id=?", (self.job["id"],)).fetchone())
        self.assertEqual(self.worker.calls, [])

    def restart(self):
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id,
            clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)
        return self.service.get_job(self.job["id"])

    def expected_proof(self, at=None, reason="controller_restarted_before_execution"):
        a = self.authorization
        return {"evidence": "server_dispatch_not_started", "details": {
            "schema_version": 1, "mode": "guarded_dispatch", "source": "controller_durable_queue", "job_id": self.job["id"],
            **{k: a[k] for k in ("controller_id", "session_id", "client_instance_id", "readiness_id", "printer_id", "stage_request_id", "print_review", "artifact")},
            "dispatch_authorization": {"schema_version": 1, "authorization_id": a["authorization_id"]},
            "previous_state": "accepted", "dispatch_started": False, "reason": reason,
            "recorded_at": utc(self.clock.wall_time if at is None else at)}}

    def assert_fenced(self, job):
        self.assertEqual(job["state"], "uncertain")
        self.assertNotEqual((job.get("result") or {}).get("evidence"), "server_dispatch_not_started")
        self.ready()
        self.assertCode("printer_action_unresolved", lambda: self.service.submit(self.body("home")))
        # Read-only work stays available, while the same printer's Print fence remains.
        read, created = self.service.submit(self.body("refresh_status"))
        self.assertTrue(created); self.assertEqual(read["kind"], "refresh_status")
        self.assertEqual(self.worker.calls, [])

    def test_exact_unclaimed_proof_is_server_only_and_consumption_stays_spent(self):
        self.admitted(); job = self.restart()
        self.assertEqual(job["state"], "failed")
        self.assertEqual(job["error"], {"code": "controller_restarted_before_execution"})
        self.assertEqual(job["result"], self.expected_proof())
        self.assertEqual(len(job["result"]["details"]), 17)
        for key in ("observed_at", "send_attempted_at", "process_id", "adapter", "execution_authorization", "serial"):
            self.assertNotIn(key, job["result"]["details"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0], 1)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_print_reviews").fetchone()[0], 1)
        self.assertEqual(self.service.db.execute("SELECT body_sha FROM jobs WHERE id=?", (job["id"],)).fetchone()[0], hashlib.sha256(self.print_raw).hexdigest())
        recovered, created = self.service.submit(self.print_raw)
        self.assertFalse(created); self.assertEqual(recovered, job)
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id))
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertFalse(self.service.status()["capabilities"]["supervised_dispatch_authorize"])
        self.assertEqual(self.worker.calls, [])

    def test_expired_historical_proof_and_restart_again_never_renew_or_rewrite_it(self):
        self.admitted(); before_binding, _ = self.record()
        review_before = self.service.get_print_review(self.review["review_id"])
        self.clock.tick(500); first = self.restart()
        self.assertEqual(first["result"], self.expected_proof())
        original = copy.deepcopy(first); self.clock.tick(100); again = self.restart()
        self.assertEqual(again, original)
        self.assertEqual(self.record()[0], before_binding)
        self.assertEqual(self.service.get_print_review(self.review["review_id"]), review_before)
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_claimed_awaiting_with_no_dispatch_is_uncertain(self):
        self.admitted(); claimed = self.service.claim_next(self.supervisor.worker_id)
        self.assertEqual(claimed["job"]["state"], "awaiting_execution")
        self.assertIsNone(self.record()[1]); self.assert_fenced(self.restart())

    def test_running_without_dispatch_is_still_uncertain(self):
        self.admitted(); self.claim()
        self.assertIsNone(self.record()[1]); self.assert_fenced(self.restart())

    def test_actual_restart_clock_rollback_never_fabricates_terminal_time(self):
        self.admitted(); self.clock.wall_time -= 1
        self.assert_fenced(self.restart())

    def test_accepted_with_execution_authorization_cannot_prove_no_dispatch(self):
        self.admitted(); binding = copy.deepcopy(self.original_binding)
        binding["execution_authorization"] = {"schema_version": 1, "readiness_id": self.authorization["readiness_id"],
            "original_owner_expires_at": self.authorization["owner_expires_at"], "original_review_expires_at": self.authorization["review_expires_at"],
            "issued_at": utc(self.clock.wall_time), "execution_expires_at": utc(self.clock.wall_time + 25)}
        self.service.db.execute("UPDATE job_supervised_print SET binding=? WHERE job=?", (json.dumps(binding), self.job["id"]))
        self.assert_fenced(self.restart())

    def test_accepted_with_durable_dispatch_timestamp_cannot_prove_no_dispatch(self):
        self.admitted()
        self.service.db.execute("UPDATE job_supervised_print SET dispatched=? WHERE job=?", (self.clock.wall_time, self.job["id"]))
        self.assert_fenced(self.restart())

    def test_previous_uncertain_result_is_immutable_and_remains_fenced(self):
        self.admitted(); self.dispatch()
        self.service.complete(self.job["id"], self.token, "uncertain", self.outcome(), error="printer_acceptance_unverified")
        original = self.service.get_job(self.job["id"])
        self.clock.tick(20); restored = self.restart()
        self.assertEqual(restored, original); self.assert_fenced(restored)

    def test_malformed_binding_keeps_get_available_and_fence_closed(self):
        self.admitted()
        for raw in ("not-json", "null", "[]", '"opaque"'):
            with self.subTest(binding=raw):
                self.service.db.execute("UPDATE jobs SET state='accepted',result=NULL,error=NULL WHERE id=?", (self.job["id"],))
                self.service.db.execute("UPDATE job_supervised_print SET binding=? WHERE job=?", (raw, self.job["id"]))
                job = self.restart(); self.assertEqual(job["id"], self.job["id"])
                self.assertIsNone(job["result"]); self.assert_fenced(job)

    def test_missing_consumed_binding_cannot_infer_never_sent(self):
        self.admitted()
        self.service.db.execute("DELETE FROM job_supervised_print WHERE job=?", (self.job["id"],))
        self.assert_fenced(self.restart())

    def test_exact_owner_review_auth_artifact_stage_client_fields_are_required(self):
        self.admitted()
        mutations = [
            lambda b: b["dispatch_authorization"].update(client_instance_id=str(uuid.uuid4())),
            lambda b: b["authorization"].update(human_readiness_confirmed=False),
            lambda b: b["dispatch_authorization"].update(stage_request_id=str(uuid.uuid4())),
            lambda b: b["dispatch_authorization"].update(schema_version=True),
            lambda b: b["dispatch_authorization"].update(owner_expires_at=utc(self.clock.wall_time + 119)),
            lambda b: b["dispatch_authorization"]["artifact"].update(byte_count=self.authorization["artifact"]["byte_count"] + 1),
            lambda b: b["review"]["options"].update(timelapse=not b["review"]["options"]["timelapse"]),
            lambda b: b.update(unexpected=True),
            lambda b: b.update(mode="legacy"),
        ]
        for index, mutate in enumerate(mutations):
            with self.subTest(mutation=index):
                binding = copy.deepcopy(self.original_binding); mutate(binding)
                self.service.db.execute("UPDATE job_supervised_print SET binding=? WHERE job=?", (json.dumps(binding), self.job["id"]))
                self.assertIsNone(self.service._accepted_guarded_no_dispatch_proof(self.original_row, self.clock.wall_time))
        self.service.db.execute("UPDATE job_supervised_print SET binding=? WHERE job=?", (json.dumps(self.original_binding), self.job["id"]))
        self.assertEqual(self.restart()["result"], self.expected_proof())

    def test_missing_completed_stage_cannot_create_proof(self):
        self.admitted()
        self.service.db.execute("UPDATE jobs SET result=NULL WHERE id=?", (self.authorization["stage_request_id"],))
        self.assert_fenced(self.restart())

    def test_review_digest_and_consumption_integrity_are_not_assumed(self):
        self.admitted()
        review_row = self.service.db.execute("SELECT * FROM print_reviews WHERE id=?", (self.review["review_id"],)).fetchone()
        self.service.db.execute("UPDATE print_reviews SET body=? WHERE id=?", (review_row["body"] + " ", self.review["review_id"]))
        self.assertIsNone(self.service._accepted_guarded_no_dispatch_proof(self.original_row, self.clock.wall_time))
        self.service.db.execute("UPDATE print_reviews SET body=? WHERE id=?", (review_row["body"], self.review["review_id"]))
        self.service.db.execute("UPDATE job_print_reviews SET consumed=consumed+1 WHERE job=?", (self.job["id"],))
        self.assert_fenced(self.restart())

    def test_startup_recovery_is_atomic_on_durable_write_failure(self):
        self.admitted(); other = str(uuid.uuid4())
        self.service.db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,NULL,'awaiting_execution',?,?,?,NULL,NULL)",
            (other, "a" * 64, "refresh_status", "synthetic-printer", "{}", self.clock.wall_time, self.clock.wall_time + 300, self.clock.wall_time))
        self.service.db.execute("CREATE TRIGGER no_proof_write BEFORE UPDATE ON jobs WHEN NEW.kind='print' AND NEW.result IS NOT NULL BEGIN SELECT RAISE(ABORT,'synthetic_write_failure'); END")
        with self.assertRaises(sqlite3.IntegrityError): self.service._recover_startup_jobs()
        self.assertFalse(self.service.db.in_transaction)
        self.assertEqual(self.service.get_job(self.job["id"])["state"], "accepted")
        self.assertIsNone(self.service.get_job(self.job["id"])["result"])
        self.assertEqual(self.service.get_job(other)["state"], "awaiting_execution")
        self.service.db.execute("DROP TRIGGER no_proof_write")
        self.service._recover_startup_jobs()
        self.assertEqual(self.service.get_job(self.job["id"])["result"], self.expected_proof())
        self.assertEqual(self.service.get_job(other)["state"], "uncertain")
        self.assertEqual(self.worker.calls, [])

    def test_worker_cannot_supply_the_server_origin_receipt(self):
        self.admitted(); proof = self.expected_proof(); self.claim()
        self.assertCode("invalid_worker_result", lambda: self.service.complete(self.job["id"], self.token, "failed", proof))
        self.assertEqual(self.service.get_job(self.job["id"])["state"], "running")

    def test_queue_expiry_exact_same_uuid_recovery_keeps_consumption_spent(self):
        self.admitted(); original_review = copy.deepcopy(self.review)
        self.clock.tick(299.999)
        self.assertEqual(self.service.get_job(self.job["id"])["state"], "accepted")
        self.clock.tick(.002)
        terminal = self.service.get_job(self.job["id"])
        self.assertEqual(terminal["state"], "failed")
        self.assertEqual(terminal["error"], {"code": "queue_expired"})
        self.assertEqual(terminal["result"], self.expected_proof(reason="queue_expired"))
        self.assertEqual(len(terminal["result"]["details"]), 17)
        self.assertEqual(self.service.get_print_review(self.review["review_id"]), original_review)
        self.assertEqual(self.record(), (self.original_binding, None))
        recovered, created = self.service.submit(self.print_raw)
        self.assertFalse(created); self.assertEqual(recovered, terminal)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0], 1)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_print_reviews").fetchone()[0], 1)
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id))
        self.clock.tick(100); self.assertEqual(self.restart(), terminal)
        self.assertEqual(self.worker.calls, [])

    def test_queue_expiry_missing_review_consumption_keeps_uncertain_fence(self):
        self.admitted()
        self.service.db.execute("DELETE FROM job_print_reviews WHERE job=?", (self.job["id"],))
        self.clock.tick(300)
        job = self.service.get_job(self.job["id"])
        self.assertEqual(job["error"], {"code": "queue_expired"})
        self.assert_fenced(job)

    def test_queue_expiry_requires_exact_consumed_binding_and_no_execution(self):
        self.admitted(); self.clock.tick(300)
        variants = ["not-json", "null", "[]", '"opaque"']
        changed = copy.deepcopy(self.original_binding)
        changed["dispatch_authorization"]["client_instance_id"] = str(uuid.uuid4())
        variants.append(json.dumps(changed))
        changed = copy.deepcopy(self.original_binding)
        changed["execution_authorization"] = {"schema_version": 1}
        variants.append(json.dumps(changed))
        for index, raw in enumerate(variants):
            with self.subTest(binding=index):
                # Fault injection restores just this synthetic accepted row.
                self.service.db.execute("UPDATE jobs SET state='accepted',result=NULL,error=NULL WHERE id=?", (self.job["id"],))
                self.service.db.execute("UPDATE job_supervised_print SET binding=? WHERE job=?", (raw, self.job["id"]))
                job = self.service.get_job(self.job["id"])
                self.assertEqual(job["error"], {"code": "queue_expired"})
                self.assert_fenced(job)
        self.service.db.execute("UPDATE jobs SET state='accepted',result=NULL,error=NULL WHERE id=?", (self.job["id"],))
        self.service.db.execute("UPDATE job_supervised_print SET binding=?,dispatched=? WHERE job=?",
            (json.dumps(self.original_binding), self.clock.wall_time, self.job["id"]))
        self.assert_fenced(self.service.get_job(self.job["id"]))

    def test_queue_expiry_claimed_keeps_lease_uncertainty(self):
        self.admitted(); claimed = self.service.claim_next(self.supervisor.worker_id)
        self.clock.tick(300)
        job = self.service.get_job(self.job["id"])
        self.assertEqual(job["error"], {"code": "worker_lease_expired"})
        self.assert_fenced(job)
        self.assertEqual(claimed["job"]["state"], "awaiting_execution")

    def test_queue_expiry_running_keeps_lease_uncertainty(self):
        self.admitted(); self.claim(); self.clock.tick(300)
        job = self.service.get_job(self.job["id"])
        self.assertEqual(job["error"], {"code": "worker_lease_expired"})
        self.assert_fenced(job)

    def test_queue_expiry_rollback_and_unknown_reason_cannot_fabricate_proof(self):
        self.admitted()
        self.assertIsNone(self.service._accepted_guarded_no_dispatch_proof(self.original_row, self.clock.wall_time, "worker_lease_expired"))
        self.clock.monotonic += 300; self.clock.wall_time -= 1
        self.assert_fenced(self.service.get_job(self.job["id"]))

    def test_queue_expiry_proof_write_failure_rolls_back_accepted_transition(self):
        self.admitted(); self.clock.tick(300)
        self.service.db.execute("CREATE TRIGGER no_expiry_proof BEFORE UPDATE ON jobs WHEN NEW.kind='print' AND NEW.result IS NOT NULL BEGIN SELECT RAISE(ABORT,'synthetic_write_failure'); END")
        with self.assertRaises(sqlite3.IntegrityError): self.service.get_job(self.job["id"])
        self.assertFalse(self.service.db.in_transaction)
        row = self.service.db.execute("SELECT * FROM jobs WHERE id=?", (self.job["id"],)).fetchone()
        self.assertEqual(row["state"], "accepted"); self.assertIsNone(row["result"]); self.assertIsNone(row["error"])
        self.assertEqual(self.record(), (self.original_binding, None))
        self.service.db.execute("DROP TRIGGER no_expiry_proof")
        self.assertEqual(self.service.get_job(self.job["id"])["result"], self.expected_proof(reason="queue_expired"))
        self.assertEqual(self.worker.calls, [])

    def loopback_request(self):
        cert, key, config = self.root / "cert.pem", self.root / "key.pem", self.root / "openssl.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", str(config),
            "-keyout", str(key), "-out", str(cert)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        self.token = secrets.token_urlsafe(32)
        self.server = ControllerHTTPServer(("127.0.0.1", 0), self.service, self.token, cert, key)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self.thread.start(); self.addCleanup(lambda: test_controller.HTTPTests.stop(self))
        self.context = ssl.create_default_context(cafile=str(cert))
        return lambda *a, **k: test_controller.HTTPTests.request(self, *a, **k)

    def save_wire(self, actual, suffix="", raw=None):
        if output := os.environ.get("NO_DISPATCH_WIRE_DIRECTORY"):
            target = Path(output) / suffix; target.mkdir(parents=True, exist_ok=True)
            if raw is None:
                (target / "actual-http-job.json").write_text(json.dumps(actual, sort_keys=True, indent=2) + "\n")
            else:
                self.assertEqual(json.loads(raw), actual)
                (target / "actual-http-job.json").write_bytes(raw)
                facts = {"response_body_sha256": hashlib.sha256(raw).hexdigest(), "response_body_byte_count": len(raw),
                    "request_body_sha256": hashlib.sha256(self.print_raw).hexdigest(), "request_body_byte_count": len(self.print_raw),
                    "get_count": 3, "identical_repost_count": 1, "worker_execute_count": 0,
                    "print_consumption_count": 1, "review_consumption_count": 1, "actual_inputs": 0}
                (target / "http-facts.json").write_text(json.dumps(facts, sort_keys=True, indent=2) + "\n")
            (target / "original-request.json").write_bytes(self.print_raw)
            (target / "public-binding.json").write_text(json.dumps({"authorization": self.authorization, "review": self.review}, sort_keys=True, indent=2) + "\n")

    def test_actual_loopback_tls_get_and_same_uuid_post_preserve_exact_proof(self):
        self.admitted(); self.clock.tick(20); terminal = self.restart()
        request = self.loopback_request()
        expected = {"job": terminal}; route = "/v1/jobs/" + terminal["id"]
        actual = request("GET", route)
        self.assertEqual(actual, (200, expected))
        self.assertEqual(request("POST", "/v1/jobs", self.print_raw, {"Content-Type": "application/json"}), (200, expected))
        self.assertEqual(request("POST", "/v1/jobs", self.print_raw + b" ", {"Content-Type": "application/json"})[0], 409)
        self.assertEqual(request("GET", route), (200, expected))
        self.assertEqual(terminal["result"], self.expected_proof())
        self.assertEqual(self.worker.calls, [])
        self.save_wire(actual[1])

    def test_actual_loopback_tls_queue_expiry_and_same_uuid_post_keep_original_request(self):
        self.admitted(); request = self.loopback_request(); route = "/v1/jobs/" + self.job["id"]
        self.assertEqual(request("GET", route)[1]["job"]["state"], "accepted")
        self.clock.tick(300.001)
        connection = http.client.HTTPSConnection("127.0.0.1", self.server.server_port, context=self.context, timeout=3)
        try:
            connection.request("GET", route, headers={"Authorization": "Bearer " + self.token})
            response = connection.getresponse(); raw = response.read()
            self.assertEqual(response.status, 200); actual = json.loads(raw)
        finally:
            connection.close()
        terminal = actual["job"]
        self.assertEqual(terminal["state"], "failed")
        self.assertEqual(terminal["error"], {"code": "queue_expired"})
        self.assertEqual(terminal["result"], self.expected_proof(reason="queue_expired"))
        self.assertEqual(request("POST", "/v1/jobs", self.print_raw, {"Content-Type": "application/json"}), (200, actual))
        self.assertEqual(request("GET", route), (200, actual))
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id))
        self.assertEqual(self.worker.calls, []); self.save_wire(actual, "queue-expiry", raw)


if __name__ == "__main__": unittest.main()
