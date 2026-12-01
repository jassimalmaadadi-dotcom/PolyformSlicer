import io
import json
import uuid
import unittest

from controller.server.service import ControllerError, ControllerService, KINDS
from controller.server.supervisor import SupervisorError, WorkerSupervisor
import test_controller
import test_supervisor
from test_controller import ControllerFixture, package
from test_supervisor import SyntheticWorker


def bound_result(job, evidence="package_opened"):
    return {"evidence": evidence, "details": {"artifact_id": job["artifact_id"],
        "artifact_sha256": job["parameters"]["artifact_sha256"], "artifact_byte_count": job["parameters"]["artifact_byte_count"],
        "requested_plate_index": job["parameters"]["plate_index"], "stage_request_id": job["id"], "printer_id": job["printer_id"],
        "review_presented": evidence == "print_review_observed", "send_performed": False}}


class PreparationServiceTests(ControllerFixture, unittest.TestCase):
    def prepare(self, **changes):
        artifact, _ = self.upload()
        self.ready(state="unknown", cloud_connected=None)
        values = {"plate_index": 1, "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]}
        raw = self.body("prepare_print", artifact_id=artifact["artifact_id"], parameters={**values, **changes})
        return raw

    def uncertain(self):
        raw = self.prepare()
        job, _ = self.service.submit(raw)
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        self.service.complete(job["id"], claim["claim_token"], "uncertain", error="worker_outcome_unknown")
        self.service.configure_preparation_reconciliation("synthetic-worker", "synthetic-printer")
        return job, raw

    def reconcile_body(self, **changes):
        return json.dumps({"controller_id": self.controller_id, "session_id": self.service.session_id,
                           "printer_id": "synthetic-printer", **changes}).encode()

    def test_preparation_needs_fresh_target_but_not_idle_or_cloud(self):
        raw = self.prepare()
        job, _ = self.service.submit(raw)
        self.assertEqual(job["state"], "accepted")
        self.assertCode("printer_not_idle", lambda: self.service.submit(self.body()))
        self.clock.tick(16)
        self.assertCode("capability_unavailable", lambda: self.service.submit(raw.replace(job["id"].encode(), str(uuid.uuid4()).encode())))

    def test_preparation_rejects_artifact_mismatch_and_wrong_plate(self):
        for changes in ({"artifact_sha256": "0" * 64}, {"artifact_byte_count": 1}, {"plate_index": 2}):
            raw = self.prepare(**changes)
            self.assertCode("artifact_binding_mismatch", lambda: self.service.submit(raw))

    def test_preparation_requires_stage_specific_exact_bound_evidence(self):
        job, _ = self.service.submit(self.prepare())
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        self.assertCode("invalid_worker_result", lambda: self.service.complete(job["id"], claim["claim_token"], "succeeded", {"evidence": "printer_acceptance_confirmed"}))
        result = bound_result(job)
        result["details"]["stage_request_id"] = str(uuid.uuid4())
        self.assertCode("artifact_binding_mismatch", lambda: self.service.complete(job["id"], claim["claim_token"], "succeeded", result))
        self.service.complete(job["id"], claim["claim_token"], "succeeded", bound_result(job))

    def test_print_does_not_accept_ui_click_or_preparation_evidence(self):
        raw = self.prepare()
        value = json.loads(raw)
        self.ready()
        job, _ = self.service.submit(self.body("print", artifact_id=value["artifact_id"], parameters=value["parameters"]))
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        for evidence in ("ui_action_confirmed", "package_opened", "status_observed"):
            self.assertCode("print_acceptance_unqualified", lambda: self.service.complete(job["id"], claim["claim_token"], "succeeded", {"evidence": evidence}))

    def test_reconcile_wrong_session_target_or_kind_rejected(self):
        job, _ = self.uncertain()
        for body, code in ((self.reconcile_body(session_id=str(uuid.uuid4())), "stale_controller_session"),
                           (self.reconcile_body(printer_id="other"), "stale_printer_selection")):
            self.assertCode(code, lambda: self.service.request_reconciliation(job["id"], body))
        self.service.configure_preparation_reconciliation("synthetic-worker", "other")
        self.assertCode("stale_printer_selection", lambda: self.service.request_reconciliation(job["id"], self.reconcile_body()))

    def test_reconciliation_requires_explicit_request_and_never_requeues_open(self):
        job, raw = self.uncertain()
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertIsNone(self.service.claim_reconciliation("synthetic-worker"))
        self.assertEqual(self.service.submit(raw)[0]["state"], "uncertain")
        self.assertIsNone(self.service.claim_reconciliation("synthetic-worker"))
        self.assertEqual(self.service.request_reconciliation(job["id"], self.reconcile_body())[0]["state"], "uncertain")
        claim = self.service.claim_reconciliation("synthetic-worker")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.service.complete_reconciliation(job["id"], claim["claim_token"])
        result = self.service.get_job(job["id"])
        self.assertEqual(result["state"], "uncertain")
        self.assertEqual(result["error"]["code"], "stage_reconciliation_unverified")

    def test_existing_stage_inspection_queues_behind_device_recovery_without_reopening(self):
        job, _ = self.uncertain()
        original = self.service.get_job(job["id"])
        self.service.device_recovery_in_progress = True
        for _ in range(2):
            saved, scheduled = self.service.request_reconciliation(job["id"], self.reconcile_body())
            self.assertTrue(scheduled)
            self.assertEqual(saved, original)
            self.assertEqual(self.service.reconcile_pending, job["id"])
            self.assertIsNone(self.service.claim_reconciliation("synthetic-worker"))
            self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.service.device_recovery_in_progress = False
        claim = self.service.claim_reconciliation("synthetic-worker")
        self.assertEqual(claim["job"]["id"], job["id"])
        self.assertIsNone(self.service.claim_reconciliation("synthetic-worker"))
        self.service.complete_reconciliation(job["id"], claim["claim_token"], bound_result(job))
        self.assertEqual(self.service.get_job(job["id"])["state"], "succeeded")
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 1)
        self.assertIsNone(self.service.claim_next("synthetic-worker"))

    def test_recovery_queue_still_rejects_wrong_context_and_unknown_job(self):
        job, _ = self.uncertain()
        self.service.device_recovery_in_progress = True
        for body, code in ((self.reconcile_body(session_id=str(uuid.uuid4())), "stale_controller_session"),
                           (self.reconcile_body(printer_id="other"), "stale_printer_selection")):
            self.assertCode(code, lambda: self.service.request_reconciliation(job["id"], body))
            self.assertIsNone(self.service.reconcile_pending)
        self.assertCode("job_not_found", lambda: self.service.request_reconciliation(str(uuid.uuid4()), self.reconcile_body()))
        self.assertIsNone(self.service.reconcile_pending)

    def test_recovery_queue_preserves_other_job_reservation(self):
        job, _ = self.uncertain()
        reserved = str(uuid.uuid4())
        self.service.reconcile_pending = reserved
        self.service.device_recovery_in_progress = True
        self.assertCode("reconciliation_busy", lambda: self.service.request_reconciliation(job["id"], self.reconcile_body()))
        self.assertEqual(self.service.reconcile_pending, reserved)
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")

    def test_read_only_reconciliation_can_succeed_without_device_panel(self):
        job, _ = self.uncertain()
        self.service.worker_update("synthetic-worker", {k: False for k in KINDS}, None)
        self.service.request_reconciliation(job["id"], self.reconcile_body())
        claim = self.service.claim_reconciliation("synthetic-worker")
        result = self.service.complete_reconciliation(job["id"], claim["claim_token"], bound_result(job))
        self.assertEqual(result["state"], "succeeded")
        self.assertFalse(self.service.request_reconciliation(job["id"], self.reconcile_body())[1])

    def test_restart_does_not_repeat_open_or_pending_inspection(self):
        job, _ = self.uncertain()
        self.service.request_reconciliation(job["id"], self.reconcile_body())
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertIsNone(self.service.claim_reconciliation("synthetic-worker"))

    def test_reconciliation_claim_expires_without_false_success(self):
        job, _ = self.uncertain()
        self.service.request_reconciliation(job["id"], self.reconcile_body())
        claim = self.service.claim_reconciliation("synthetic-worker")
        self.clock.tick(121)
        self.assertCode("stale_worker_claim", lambda: self.service.complete_reconciliation(job["id"], claim["claim_token"], bound_result(job)))
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")

    def test_replacement_adapter_invalidates_old_reconciliation_claim(self):
        job, _ = self.uncertain()
        self.service.request_reconciliation(job["id"], self.reconcile_body())
        claim = self.service.claim_reconciliation("synthetic-worker")
        self.service.configure_preparation_reconciliation("replacement-worker", "synthetic-printer")
        self.assertCode("stale_worker_claim", lambda: self.service.complete_reconciliation(job["id"], claim["claim_token"], bound_result(job)))
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")


class StageWorker(SyntheticWorker):
    def __init__(self, fixture):
        super().__init__(fixture)
        self.inspection_changes = {}

    def request(self, command, **arguments):
        if command == "capabilities":
            return {"ok": True, "result": {"mutationsEnabled": True, "uiPreparationConfigured": True,
                    "supportedCommands": ["inspectDevice", "stagePackage", "inspectStage", *KINDS]}}
        if command not in ("stagePackage", "inspectStage"):
            return super().request(command, **arguments)
        self.calls.append((command, arguments))
        job = self.fixture.service.get_job(arguments["request_id"])
        if command == "stagePackage":
            self.fixture.assertEqual(job["state"], "running")
            self.fixture.assertIn("artifactPath", arguments["fields"])
            return {"ok": False, "state": "uncertain", "result": {"evidence": "open_request_delivered"}}
        self.fixture.assertEqual(set(arguments["fields"]), {"parameters"})
        self.fixture.assertEqual(arguments["fields"]["parameters"]["artifactId"], job["artifact_id"])
        observation = {"artifactID": job["artifact_id"], "artifactSHA256": job["parameters"]["artifact_sha256"],
                       "artifactBytes": job["parameters"]["artifact_byte_count"], "stagedFilename": "stage-" + job["id"] + ".gcode.3mf",
                       "stagedFileVerified": True, "uniqueDocumentTitleVerified": True, "instanceBindingVerified": True,
                       "candidateBasis": "uniqueGeneratedDocumentTitle", "sendImplemented": False,
                       "reviewPresented": False, "previewVerified": False, "openRequestDelivered": False, **self.inspection_changes}
        return {"ok": True, "state": "succeeded", "result": {"mutationsEnabled": False, "evidence": "package_opened", "packageStage": observation}}


class PreparationAdapterTests(unittest.TestCase):
    setUp = test_supervisor.SupervisorTests.setUp

    def prepare(self):
        self.worker = StageWorker(self)
        self.supervisor = WorkerSupervisor(self.service, self.worker, printer_id="synthetic-id", printer_label="Synthetic printer",
                                           qualified_commands=("refresh_status", "prepare_print"))
        self.supervisor.refresh()
        payload = package()
        import hashlib
        artifact, _ = self.service.upload(str(uuid.uuid4()), hashlib.sha256(payload).hexdigest(), len(payload), io.BytesIO(payload))
        raw = json.dumps({"id": str(uuid.uuid4()), "controller_id": self.service.controller_id, "session_id": self.service.session_id,
              "kind": "prepare_print", "printer_id": "synthetic-id", "artifact_id": artifact["artifact_id"],
              "parameters": {"plate_index": 1, "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]}}).encode()
        job, _ = self.service.submit(raw)
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        return job

    def request_inspection(self, job):
        self.service.request_reconciliation(job["id"], json.dumps({"controller_id": self.service.controller_id,
            "session_id": self.service.session_id, "printer_id": job["printer_id"]}).encode())

    def test_stage_runs_once_then_explicit_same_id_inspection_only(self):
        job = self.prepare()
        self.assertIsNone(self.supervisor.run_next())
        self.assertIsNone(self.supervisor.reconcile_next())
        self.request_inspection(job)
        result = self.supervisor.reconcile_next()
        self.assertEqual(result["state"], "succeeded")
        self.assertEqual(result["result"], bound_result(job))
        self.assertEqual([c for c, _ in self.worker.calls if c in ("stagePackage", "inspectStage")], ["stagePackage", "inspectStage"])
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_unverified_stage_binding_never_succeeds(self):
        job = self.prepare()
        for changes in ({"artifactSHA256": "0" * 64}, {"stagedFilename": "another.gcode.3mf"},
                        {"instanceBindingVerified": False}, {"uniqueDocumentTitleVerified": False},
                        {"stagedFileVerified": False}, {"sendImplemented": True}, {"openRequestDelivered": True}):
            self.worker.inspection_changes = changes
            self.request_inspection(job)
            self.assertEqual(self.supervisor.reconcile_next()["state"], "uncertain")
        self.assertEqual(len([c for c, _ in self.worker.calls if c == "stagePackage"]), 1)


class PreparationHTTPTests(test_controller.HTTPTests):
    # Reuse TLS fixture without inheriting the original HTTP test cases.
    test_authentication_health_and_private_error = None
    test_tls_untrusted_certificate_is_rejected = None
    test_lengths_transfer_encoding_and_duplicate_ids = None
    test_https_artifact_and_job_roundtrip = None

    def test_reconciliation_route_auth_binding_and_response(self):
        self.ready(state="unknown", cloud_connected=None)
        artifact, _ = self.upload()
        raw = self.body("prepare_print", artifact_id=artifact["artifact_id"], parameters={"plate_index": 1,
            "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]})
        status, response = self.request("POST", "/v1/jobs", raw, {"Content-Type": "application/json"})
        self.assertEqual(status, 201)
        job = response["job"]
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        self.service.complete(job["id"], claim["claim_token"], "uncertain")
        self.service.configure_preparation_reconciliation("synthetic-worker", "synthetic-printer")
        body = json.dumps({"controller_id": self.controller_id, "session_id": self.service.session_id, "printer_id": "synthetic-printer"}).encode()
        route = "/v1/jobs/" + job["id"] + "/reconcile"
        self.assertEqual(self.request("POST", route, body, {"Content-Type": "application/json"}, token=False)[0], 401)
        self.assertEqual(self.request("POST", route, body, {"Content-Type": "application/json"})[0], 202)
        claim = self.service.claim_reconciliation("synthetic-worker")
        self.service.complete_reconciliation(job["id"], claim["claim_token"], bound_result(job))
        self.assertEqual(self.request("GET", "/v1/jobs/" + job["id"])[1]["job"]["state"], "succeeded")
        self.assertEqual(self.request("POST", route, body, {"Content-Type": "application/json"})[0], 200)


if __name__ == "__main__":
    unittest.main()
