"""S04 regressions use temporary ledgers and synthetic printer observations."""
import json
import unittest

from controller.server.service import ControllerService
import test_controller
from test_preparation import bound_result


class DispatchFenceTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.artifact, _ = self.upload()

    def intent(self, kind="print", printer="synthetic-printer"):
        values = {"jog": {"axis": "x", "distance_mm": 1}, "home": {"axes": ["x", "y", "z"]},
                  "ams_dry_start": {"ams_id": "synthetic-ams", "temperature_c": 40, "duration_minutes": 30},
                  "ams_dry_stop": {"ams_id": "synthetic-ams"}, "refresh_status": {}}
        artifact = {}
        if kind in ("print", "prepare_print"):
            values[kind] = {"plate_index": 1, "artifact_sha256": self.artifact["sha256"],
                            "artifact_byte_count": self.artifact["byte_count"]}
            artifact = {"artifact_id": self.artifact["artifact_id"]}
        return self.body(kind, printer_id=printer, parameters=values[kind], **artifact)

    def running(self, kind="print", printer="synthetic-printer"):
        self.ready(id=printer)
        raw = self.intent(kind, printer)
        job, _ = self.service.submit(raw)
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["id"], job["id"])
        self.service.mark_running(job["id"], claim["claim_token"])
        return job, raw, claim

    def uncertain(self, kind="print", printer="synthetic-printer"):
        job, raw, claim = self.running(kind, printer)
        self.service.complete(job["id"], claim["claim_token"], "uncertain", error="worker_outcome_unknown")
        return job, raw, claim

    def restart(self):
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id,
                                         clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)

    def assertStartFenced(self, kind="print", printer="synthetic-printer"):
        self.assertCode("printer_action_unresolved", lambda: self.service.submit(self.intent(kind, printer)))

    def test_uncertain_print_blocks_new_uuid_and_exact_original_stays_uncertain(self):
        first, raw, _ = self.uncertain()
        self.assertStartFenced()
        repeated, created = self.service.submit(raw)
        self.assertFalse(created)
        self.assertEqual(repeated["id"], first["id"])
        self.assertEqual(repeated["state"], "uncertain")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 1)

    def test_already_accepted_print_is_not_claimed_after_prior_print_becomes_uncertain(self):
        first, _, claim = self.running()
        self.clock.tick(1)
        second, _ = self.service.submit(self.intent())
        self.service.complete(first["id"], claim["claim_token"], "uncertain", error="worker_outcome_unknown")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertEqual(self.service.get_job(second["id"])["state"], "accepted")
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")

    def test_uncertainty_fence_survives_restart_and_fresh_idle_cloud_observation(self):
        first, raw, _ = self.uncertain()
        self.restart()
        self.ready(state="idle", cloud_connected=True)
        self.assertStartFenced()
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")
        self.assertEqual(self.service.submit(raw)[0]["state"], "uncertain")

    def test_restart_after_possible_start_creates_persistent_fence(self):
        first, _, _ = self.running()
        self.restart()
        self.ready(state="idle", cloud_connected=True)
        self.assertEqual(self.service.get_job(first["id"])["error"]["code"], "controller_restarted")
        self.assertStartFenced()
        self.assertIsNone(self.service.claim_next("synthetic-worker"))

    def test_worker_lease_timeout_fences_start_and_rejects_late_resolution(self):
        first, _, claim = self.running()
        self.clock.tick(121)
        self.ready(state="idle", cloud_connected=True)
        self.assertStartFenced()
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")
        self.assertEqual(self.service.get_job(first["id"])["error"]["code"], "worker_lease_expired")
        self.assertCode("stale_worker_claim", lambda: self.service.complete(first["id"], claim["claim_token"], "failed"))
        self.assertStartFenced()
        self.assertIsNone(self.service.claim_next("synthetic-worker"))

    def test_unresolved_physical_start_fences_each_new_physical_start_kind(self):
        kinds = ("print", "home", "jog", "ams_dry_start")
        for original in kinds:
            printer = "synthetic-" + original
            self.uncertain(original, printer)
            for candidate in kinds:
                with self.subTest(original=original, candidate=candidate):
                    self.assertStartFenced(candidate, printer)

    def test_uncertain_printer_does_not_fence_unrelated_target(self):
        first, _, _ = self.uncertain()
        self.ready(id="unrelated-printer", state="idle", cloud_connected=True)
        second, _ = self.service.submit(self.intent(printer="unrelated-printer"))
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["id"], second["id"])
        self.assertEqual(claim["job"]["printer_id"], "unrelated-printer")
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")

    def test_read_get_status_and_refresh_pass_queued_fenced_print_without_clearing_it(self):
        first, _, claim = self.running()
        self.clock.tick(1)
        second, _ = self.service.submit(self.intent())
        self.service.complete(first["id"], claim["claim_token"], "uncertain", error="worker_outcome_unknown")
        self.clock.tick(1)
        refresh, _ = self.service.submit(self.intent("refresh_status"))
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")
        self.assertEqual(self.service.status()["printer"]["state"], "idle")
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["id"], refresh["id"])
        self.service.mark_running(refresh["id"], claim["claim_token"])
        self.service.complete(refresh["id"], claim["claim_token"], "succeeded", {"evidence": "status_observed"})
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")
        self.assertEqual(self.service.get_job(second["id"])["state"], "accepted")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertStartFenced()

    def test_uncertain_preparation_does_not_create_physical_start_fence(self):
        prepared, _, _ = self.uncertain("prepare_print")
        printed, _ = self.service.submit(self.intent())
        self.assertEqual(self.service.claim_next("synthetic-worker")["job"]["id"], printed["id"])
        self.assertEqual(self.service.get_job(prepared["id"])["state"], "uncertain")

    def test_preparation_inspection_cannot_clear_unresolved_print(self):
        prepared, _, _ = self.uncertain("prepare_print")
        printed, _, _ = self.uncertain()
        self.service.configure_preparation_reconciliation("synthetic-worker", "synthetic-printer")
        raw = json.dumps({"controller_id": self.controller_id, "session_id": self.service.session_id,
                          "printer_id": "synthetic-printer"}).encode()
        self.assertTrue(self.service.request_reconciliation(prepared["id"], raw)[1])
        inspection = self.service.claim_reconciliation("synthetic-worker")
        result = self.service.complete_reconciliation(prepared["id"], inspection["claim_token"], bound_result(prepared))
        self.assertEqual(result["state"], "succeeded")
        self.assertEqual(self.service.get_job(printed["id"])["state"], "uncertain")
        self.assertCode("reconciliation_not_supported", lambda: self.service.request_reconciliation(printed["id"], raw))
        self.assertStartFenced()

    def test_stop_remains_separate_and_does_not_resolve_uncertain_start(self):
        first, _, _ = self.uncertain("ams_dry_start")
        stop, _ = self.service.submit(self.intent("ams_dry_stop"))
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["id"], stop["id"])
        self.service.mark_running(stop["id"], claim["claim_token"])
        self.service.complete(stop["id"], claim["claim_token"], "failed", error="worker_rejected")
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")
        self.assertStartFenced("ams_dry_start")

    def test_known_preaction_failure_does_not_create_uncertainty_fence(self):
        self.ready()
        first, _ = self.service.submit(self.intent())
        claim = self.service.claim_next("synthetic-worker")
        # This explicit existing completion occurs before mark_running/Open.
        self.service.complete(first["id"], claim["claim_token"], "failed", error="worker_rejected")
        second, _ = self.service.submit(self.intent())
        self.assertEqual(self.service.claim_next("synthetic-worker")["job"]["id"], second["id"])


class DispatchFenceHTTPTests(test_controller.HTTPTests):
    test_authentication_health_and_private_error = None
    test_tls_untrusted_certificate_is_rejected = None
    test_lengths_transfer_encoding_and_duplicate_ids = None
    test_https_artifact_and_job_roundtrip = None

    def test_authenticated_reads_and_refresh_available_with_uncertain_physical_start(self):
        self.ready()
        artifact, _ = self.upload()
        parameters = {"plate_index": 1, "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]}
        raw = self.body("print", artifact_id=artifact["artifact_id"], parameters=parameters)
        first, _ = self.service.submit(raw)
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(first["id"], claim["claim_token"])
        self.service.complete(first["id"], claim["claim_token"], "uncertain", error="worker_outcome_unknown")
        route = "/v1/jobs/" + first["id"]
        self.assertEqual(self.request("GET", route, token=False)[0], 401)
        status, body = self.request("GET", route)
        self.assertEqual(status, 200)
        self.assertEqual(body["job"]["state"], "uncertain")
        self.assertEqual(self.request("GET", "/v1/status")[0], 200)
        raw = self.body("print", artifact_id=artifact["artifact_id"], parameters=parameters)
        status, body = self.request("POST", "/v1/jobs", raw, {"Content-Type": "application/json"})
        self.assertEqual(status, 409)
        self.assertEqual(body["error"]["code"], "printer_action_unresolved")
        status, body = self.request("POST", "/v1/jobs", self.body("refresh_status"), {"Content-Type": "application/json"})
        self.assertEqual(status, 201)
        self.assertEqual(self.service.claim_next("synthetic-worker")["job"]["id"], body["job"]["id"])


if __name__ == "__main__":
    unittest.main()
