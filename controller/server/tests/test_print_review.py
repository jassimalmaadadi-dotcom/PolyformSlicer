"""Synthetic review ledger checks; no Studio, account or printer access."""
from concurrent.futures import ThreadPoolExecutor
import copy
import hashlib
import json
import unittest
from unittest import mock
import uuid

from controller.server.service import ControllerError, ControllerService, KINDS, timestamp
from controller.server.print_review import canonical
from controller.server.supervisor import WorkerSupervisor
from review_fixture import context
import test_controller
from test_print_acceptance import SuccessfulPrintWorker


class PrintReviewTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.archive_bytes = test_controller.package()
        self.artifact, _ = self.upload(self.archive_bytes)
        self.ready()
        self.observation = context("synthetic-printer", self.clock.wall_time, self.binding(self.artifact))
        self.publish()

    @staticmethod
    def binding(artifact, revision=71):
        return {"artifact_id": artifact["artifact_id"], "sha256": artifact["sha256"], "byte_count": artifact["byte_count"],
                "plate_index": 1, "project_revision": revision}

    def publish(self, value=None):
        self.service.publish_print_review_context(self.service.worker["id"], value or self.observation)

    def review_body(self, **changes):
        return {"schema_version": 1, "controller_id": self.controller_id, "session_id": self.service.session_id,
                "printer_id": "synthetic-printer", "artifact_id": self.artifact["artifact_id"],
                "parameters": {"plate_index": 1, "artifact_sha256": self.artifact["sha256"],
                               "artifact_byte_count": self.artifact["byte_count"], "project_revision": 71}, **changes}

    def review(self, **changes):
        return self.service.issue_print_review(json.dumps(self.review_body(**changes)).encode())

    def intent(self, review, **changes):
        body = self.review_body()
        body.pop("schema_version")
        body.update(id=str(uuid.uuid4()), kind="print", print_review={"schema_version": 1,
                    "review_id": review["review_id"], "review_sha256": review["review_sha256"]})
        body.update(changes)
        return json.dumps(body).encode()

    def claim(self, review):
        job, _ = self.service.submit(self.intent(review))
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["id"], job["id"])
        return job, claim

    def test_review_is_canonical_and_immutable_after_caller_changes(self):
        review = self.review()
        stored = copy.deepcopy(review)
        digest_body = {k: v for k, v in review.items() if k != "review_sha256"}
        self.assertEqual(hashlib.sha256(canonical(digest_body)).hexdigest(), review["review_sha256"])
        self.observation["mapping"][0]["slot_id"] = "A2"
        review["options"]["bed_leveling"] = "off"
        self.assertEqual(self.service.get_print_review(stored["review_id"]), stored)

    def test_unknown_hardware_and_unqualified_observation_are_blocked(self):
        unknown = copy.deepcopy(self.observation)
        unknown["target"]["serial"] = None
        unknown["observation"]["qualified"] = False
        self.publish(unknown)
        review = self.review()
        self.assertIn("hardware_identity_unqualified", review["blockers"])
        self.assertIn("review_observation_unqualified", review["blockers"])
        self.assertCode("print_review_blocked", lambda: self.service.submit(self.intent(review)))
        self.publish()
        self.assertCode("print_review_blocked", lambda: self.service.submit(self.intent(review)))

    def test_missing_pairing_is_explicit_and_blocked(self):
        self.service.paired_client_id = None  # synthetic unpaired service context
        review = self.review()
        self.assertIsNone(review["paired_client_id"])
        self.assertIn("paired_client_unqualified", review["blockers"])
        self.assertCode("print_review_blocked", lambda: self.service.submit(self.intent(review)))

    def test_trusted_ui_freshness_can_omit_vendor_timestamp(self):
        review = self.review()
        self.assertIsNone(review["observation"]["source_reported_at"])
        self.assertEqual(review["blockers"], [])
        self.assertTrue(self.service.submit(self.intent(review))[1])
        vendor = copy.deepcopy(self.observation)
        vendor["observation"]["freshness_method"] = "vendor_report"
        self.publish(vendor)
        self.assertIn("vendor_report_stale", self.review()["blockers"])

    def test_creation_never_enables_print_capability(self):
        printer = self.service.worker["printer"]
        self.service.worker_update("synthetic-worker", {k: k == "refresh_status" for k in KINDS}, printer)
        self.publish()
        before = self.service.status()["capabilities"]
        review = self.review()
        self.assertEqual(before, self.service.status()["capabilities"])
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertCode("capability_unavailable", lambda: self.service.submit(self.intent(review)))

    def test_client_cannot_publish_hardware_in_review_creation(self):
        self.assertCode("invalid_print_review", lambda: self.review(context=self.observation))
        self.assertCode("invalid_print_review", lambda: self.review(artifact=self.binding(self.artifact)))

    def test_absent_loaded_artifact_creates_explicitly_blocked_review(self):
        unknown = copy.deepcopy(self.observation)
        unknown["artifact"] = None
        self.publish(unknown)
        review = self.review()
        self.assertIn("prepared_artifact_unqualified", review["blockers"])
        self.assertCode("print_review_blocked", lambda: self.service.submit(self.intent(review)))

    def test_loaded_a_cannot_qualify_uploaded_b_or_different_revision(self):
        # Both archives have a real synthetic plate 1; B is independently uploaded.
        other, _ = self.upload(test_controller.package([("Metadata/review_b.json", "{}")]))
        self.assertNotEqual(other["artifact_id"], self.artifact["artifact_id"])
        self.assertNotEqual(other["sha256"], self.artifact["sha256"])
        params = {"plate_index": 1, "artifact_sha256": other["sha256"], "artifact_byte_count": other["byte_count"], "project_revision": 72}
        self.assertCode("print_review_binding_mismatch", lambda: self.review(artifact_id=other["artifact_id"], parameters=params))
        # ZIP timestamps vary. Only the upload ID should differ here.
        same_bytes, _ = self.upload(self.archive_bytes)
        self.assertNotEqual(same_bytes["artifact_id"], self.artifact["artifact_id"])
        self.assertEqual(same_bytes["sha256"], self.artifact["sha256"])
        self.assertCode("print_review_binding_mismatch", lambda: self.review(artifact_id=same_bytes["artifact_id"]))
        params = {**self.review_body()["parameters"], "project_revision": 72}
        self.assertCode("print_review_binding_mismatch", lambda: self.review(parameters=params))

    def test_loaded_artifact_change_rechecked_at_claim_run_and_pre_dispatch(self):
        review = self.review()
        job, _ = self.service.submit(self.intent(review))
        other, _ = self.upload(test_controller.package([("Metadata/review_b.json", "{}")]))
        changed = copy.deepcopy(self.observation)
        changed["artifact"] = self.binding(other, revision=72)
        # Everything else, including target/adapter generations, is unchanged.
        self.publish(changed)
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.publish()
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["id"], job["id"])
        self.publish(changed)
        self.assertCode("stale_print_review", lambda: self.service.mark_running(job["id"], claim["claim_token"]))
        self.publish()
        self.service.mark_running(job["id"], claim["claim_token"])
        self.publish(changed)
        self.assertCode("stale_print_review", lambda: self.service.authorize_print_dispatch(job["id"], claim["claim_token"]))
        self.assertEqual(self.service.get_job(job["id"])["state"], "running")
        self.assertEqual(self.service.get_print_review(review["review_id"]), review)

    def test_strict_mapping_options_and_revision_types(self):
        for mutation in (lambda c: c["mapping"][0].update(filament_index=True),
                         lambda c: c["artifact"].update(byte_count=True),
                         lambda c: c["artifact"].update(project_revision=-1),
                         lambda c: c["artifact"].update(sha256="not-a-digest"),
                         lambda c: c["mapping"][0].update(project_filament_group=0),
                         lambda c: c["mapping"][0].update(hotend_identifier="L"),
                         lambda c: c["options"].update(vibration_calibration="off"),
                         lambda c: c["options"].update(nozzle_offset_calibration=True)):
            invalid = copy.deepcopy(self.observation)
            mutation(invalid)
            self.assertCode("invalid_print_review_context", lambda: self.publish(invalid))
        body = self.review_body()
        body["parameters"]["project_revision"] = True
        self.assertCode("invalid_parameters", lambda: self.service.issue_print_review(json.dumps(body).encode()))

    def test_digest_revision_and_artifact_bindings_are_checked(self):
        review = self.review()
        value = json.loads(self.intent(review))
        value["print_review"]["review_sha256"] = "0" * 64
        self.assertCode("print_review_digest_mismatch", lambda: self.service.submit(json.dumps(value).encode()))
        value = json.loads(self.intent(review))
        value["parameters"]["project_revision"] += 1
        self.assertCode("print_review_binding_mismatch", lambda: self.service.submit(json.dumps(value).encode()))
        other, _ = self.upload(self.archive_bytes)
        self.assertNotEqual(other["artifact_id"], self.artifact["artifact_id"])
        self.assertEqual(other["sha256"], self.artifact["sha256"])
        self.assertCode("print_review_binding_mismatch", lambda: self.service.submit(self.intent(review, artifact_id=other["artifact_id"])))
        for key, wrong in (("artifact_sha256", "1" * 64), ("artifact_byte_count", self.artifact["byte_count"] + 1), ("plate_index", 2)):
            value = json.loads(self.intent(review))
            value["parameters"][key] = wrong
            self.assertCode("artifact_binding_mismatch", lambda: self.service.submit(json.dumps(value).encode()))

    def test_new_attempt_cannot_reuse_consumed_review_even_after_known_failure(self):
        review = self.review()
        raw = self.intent(review)
        first, _ = self.service.submit(raw)
        self.assertFalse(self.service.submit(raw)[1])
        self.assertCode("print_review_consumed", lambda: self.service.submit(self.intent(review)))
        claim = self.service.claim_next("synthetic-worker")
        self.service.complete(first["id"], claim["claim_token"], "failed", error="worker_rejected")
        self.assertCode("print_review_consumed", lambda: self.service.submit(self.intent(review)))
        self.assertTrue(self.service.submit(self.intent(self.review()))[1])

    def test_simultaneous_clients_cannot_consume_one_review_twice(self):
        review = self.review()
        bodies = [self.intent(review), self.intent(review)]
        def submit(raw):
            try:
                return self.service.submit(raw)[1]
            except ControllerError as error:
                return error.code
        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = list(pool.map(submit, bodies))
        self.assertCountEqual(outcomes, [True, "print_review_consumed"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_print_reviews").fetchone()[0], 1)

    def test_changed_target_adapter_mapping_and_options_skip_queued_print(self):
        review = self.review()
        job, _ = self.service.submit(self.intent(review))
        mutations = (lambda c: c["target"].update(serial="DIFFERENT-SYNTHETIC-SERIAL"),
                     lambda c: c["target"].update(hardware_generation=str(uuid.uuid4())),
                     lambda c: c["adapter"].update(session_generation=str(uuid.uuid4())),
                     lambda c: c["mapping"][0].update(slot_id="A2"),
                     lambda c: c["options"].update(nozzle_offset_calibration="off"))
        for mutation in mutations:
            changed = copy.deepcopy(self.observation)
            mutation(changed)
            self.publish(changed)
            self.assertIsNone(self.service.claim_next("synthetic-worker"))
            self.assertEqual(self.service.get_job(job["id"])["state"], "accepted")

    def test_claimed_print_rechecks_mapping_before_running(self):
        job, claim = self.claim(self.review())
        changed = copy.deepcopy(self.observation)
        changed["mapping"][0]["slot_id"] = "A2"
        self.publish(changed)
        self.assertCode("stale_print_review", lambda: self.service.mark_running(job["id"], claim["claim_token"]))
        self.assertEqual(self.service.get_job(job["id"])["state"], "awaiting_execution")

    def test_one_hundred_twenty_second_snapshot_accepts_unchanged_context_freshly_renewed_at_twenty_seconds(self):
        review = self.review()
        self.assertEqual(timestamp(review["expires_at"]) - timestamp(review["created_at"]), 120)
        self.clock.tick(20)
        self.ready()
        self.publish(context("synthetic-printer", self.clock.wall_time, self.binding(self.artifact)))
        job, created = self.service.submit(self.intent(review))
        self.assertTrue(created)
        self.assertEqual(job["state"], "accepted")
        self.assertEqual(self.service.get_print_review(review["review_id"]), review)

    def test_snapshot_lifetime_does_not_extend_current_context_freshness(self):
        review = self.review()
        self.clock.tick(20)
        self.ready()
        self.assertCode("stale_print_review", lambda: self.service.submit(self.intent(review)))
        # Republishing old timestamps renews the capture stamp only, not the
        # underlying observation. Its independent 15-second check still fails.
        self.publish()
        self.assertCode("stale_print_review", lambda: self.service.submit(self.intent(review)))

    def test_freshly_renewed_changed_mapping_rejects_unexpired_snapshot(self):
        review = self.review()
        self.clock.tick(20)
        self.ready()
        changed = context("synthetic-printer", self.clock.wall_time, self.binding(self.artifact))
        changed["mapping"][0]["slot_id"] = "A2"
        self.publish(changed)
        self.assertCode("stale_print_review", lambda: self.service.submit(self.intent(review)))

    def test_snapshot_expires_at_one_hundred_twenty_seconds_even_with_fresh_unchanged_context(self):
        review = self.review()
        self.clock.tick(120)
        self.ready()
        self.publish(context("synthetic-printer", self.clock.wall_time, self.binding(self.artifact)))
        self.assertCode("print_review_expired", lambda: self.service.submit(self.intent(review)))

    def test_expiry_checks_monotonic_time_despite_wall_clock_rollback(self):
        review = self.review()
        self.clock.monotonic += 120
        self.clock.wall_time -= 30
        self.ready()
        self.publish(context("synthetic-printer", self.clock.wall_time, self.binding(self.artifact)))
        self.assertCode("print_review_expired", lambda: self.service.submit(self.intent(review)))

    def test_expired_queued_review_is_not_claimed_after_fresh_observation(self):
        review = self.review()
        job, _ = self.service.submit(self.intent(review))
        self.clock.tick(120)
        self.ready()
        self.publish(context("synthetic-printer", self.clock.wall_time, self.binding(self.artifact)))
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertEqual(self.service.get_job(job["id"])["state"], "accepted")
        self.assertEqual(self.service.get_print_review(review["review_id"]), review)

    def test_restart_keeps_review_and_consumption_but_invalidates_old_boot(self):
        review = self.review()
        unused = self.review()
        raw = self.intent(review)
        job, _ = self.service.submit(raw)
        paired = self.service.paired_client_id
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, paired_client_id=paired,
                                         clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)
        self.ready()
        self.publish()
        self.assertEqual(self.service.get_print_review(review["review_id"]), review)
        # Consuming a review alone cannot prove that physical dispatch never began.
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")
        self.assertFalse(self.service.submit(raw)[1])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_print_reviews").fetchone()[0], 1)
        # Admission checks the unresolved printer fence first; the old boot
        # reference remains independently invalid at the review ledger gate.
        self.assertCode("stale_print_review", lambda: self.service._review_ready(
            {"schema_version": 1, "review_id": unused["review_id"], "review_sha256": unused["review_sha256"]},
            "synthetic-printer", self.artifact["artifact_id"], self.review_body()["parameters"]))
        self.assertCode("printer_action_unresolved", lambda: self.service.submit(self.intent(unused)))
        self.assertCode("printer_action_unresolved", lambda: self.service.submit(self.intent(self.review())))

    def test_review_cannot_be_changed_in_persisted_body_without_digest_failure(self):
        review = self.review()
        self.service.db.execute("UPDATE print_reviews SET body=? WHERE id=?", ("{}", review["review_id"]))
        self.assertCode("print_review_integrity", lambda: self.service.get_print_review(review["review_id"]))

    def test_last_check_blocks_context_changed_after_durable_running(self):
        worker = SuccessfulPrintWorker(self, "printer_acceptance_confirmed")
        supervisor = WorkerSupervisor(self.service, worker, printer_id="synthetic-printer", printer_label="Offline test fixture", qualified_commands=("print",))
        self.service.worker_update(supervisor.worker_id, {k: True for k in KINDS}, self.service.worker["printer"])
        self.publish()
        job, _ = self.service.submit(self.intent(self.review()))
        mark = self.service.mark_running
        def changed_after_running(*arguments):
            mark(*arguments)
            changed = copy.deepcopy(self.observation)
            changed["options"]["flow_calibration"] = "on"
            self.publish(changed)
        with mock.patch.object(self.service, "mark_running", side_effect=changed_after_running):
            completed = supervisor.run_next()
        self.assertEqual(completed["id"], job["id"])
        self.assertEqual(completed["state"], "uncertain")
        self.assertEqual([call for call in worker.calls if call[0] == "print"], [])


class PrintReviewHTTPTests(test_controller.HTTPTests):
    test_authentication_health_and_private_error = None
    test_tls_untrusted_certificate_is_rejected = None
    test_lengths_transfer_encoding_and_duplicate_ids = None
    test_https_artifact_and_job_roundtrip = None

    def test_authenticated_review_creation_and_read_are_non_actuating(self):
        artifact, _ = self.upload()
        body = {"schema_version": 1, "controller_id": self.controller_id, "session_id": self.service.session_id,
                "printer_id": "synthetic-printer", "artifact_id": artifact["artifact_id"],
                "parameters": {"plate_index": 1, "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"], "project_revision": 71}}
        self.assertEqual(self.request("GET", "/v1/contracts/print-review", token=False)[0], 401)
        status, contract = self.request("GET", "/v1/contracts/print-review")
        self.assertEqual(status, 200)
        self.assertFalse(contract["dispatch_qualified"])
        self.assertFalse(contract["acceptance_qualified"])
        status, response = self.request("POST", "/v1/print-reviews", json.dumps(body).encode(), {"Content-Type": "application/json"})
        self.assertEqual(status, 201)
        review = response["review"]
        self.assertIn("print_review_context_unavailable", review["blockers"])
        self.assertIn("prepared_artifact_unqualified", review["blockers"])
        self.assertEqual(self.request("GET", "/v1/print-reviews/" + review["review_id"])[1], response)
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        body["context"] = context("synthetic-printer", self.clock.wall_time)
        self.assertEqual(self.request("POST", "/v1/print-reviews", json.dumps(body).encode(), {"Content-Type": "application/json"})[0], 400)


if __name__ == "__main__":
    unittest.main()
