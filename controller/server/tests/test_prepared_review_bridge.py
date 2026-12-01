"""Synthetic prepared-review bridge only; no account, GUI or printer operations."""
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import threading
import unittest
import uuid
from unittest import mock

from controller.server.service import ControllerError, ControllerService, KINDS, utc
from controller.server.supervised_server import load_worker_config
from controller.server.supervisor import SupervisorError, WorkerSupervisor
import test_controller
from test_connect_preparation import ConnectWorker, SYNTHETIC_SERIAL
from test_preparation import bound_result


class BoundReviewWorker(ConnectWorker):
    def __init__(self, fixture):
        super().__init__(fixture)
        self.process_started_at = fixture.clock.wall_time - 100
        self.changes = []
        self.before_review_return = None
        self.review_entered = self.review_release = None

    def metadata(self):
        # Advancing observation time does not restart the retained process.
        return {**super().metadata(), "processStartedAt": self.process_started_at}

    def request(self, command, **arguments):
        if command != "prepareConnectReview":
            return super().request(command, **arguments)
        self.calls.append((command, arguments))
        fields, navigation = arguments["fields"], arguments["request_id"]
        self.fixture.assertEqual(set(fields), {"stageRequestId", "expectedPrinterSerial", "expectedPrinterLabel", "parameters"})
        self.fixture.assertEqual(fields["expectedPrinterSerial"], SYNTHETIC_SERIAL)
        self.fixture.assertEqual(fields["expectedPrinterLabel"], "Synthetic H2C")
        self.fixture.assertEqual(set(fields["parameters"]), {"artifactId", "artifactSHA256", "artifactBytes", "plateIndex", "projectRevision"})
        job = self.fixture.service.get_job(fields["stageRequestId"])
        self.fixture.assertNotEqual(navigation, job["id"])
        values = job["parameters"]
        stage = {"artifactID": job["artifact_id"], "artifactSHA256": values["artifact_sha256"],
                 "artifactBytes": values["artifact_byte_count"], "stagedFilename": "stage-" + job["id"] + ".gcode.3mf",
                 "candidateBasis": "connectImportAttemptExactPreopenFilenameSummaryAndContinuousReview", "stagedFileVerified": True,
                 "uniqueImportedFilenameVerified": True, "instanceBindingVerified": True, "packageSummaryVerified": True,
                 "openRequestDelivered": False, "sendImplemented": False, "previewVerified": False,
                 "reviewPresented": True, "acceptanceConfirmed": False}
        payload = {**self.metadata(), "evidence": "connect_bound_review_observed",
            "deviceIdentity": {"model": "H2C", "serialSHA256": hashlib.sha256(SYNTHETIC_SERIAL.encode()).hexdigest(),
                "firmware": "01.02.03.04", "accessoryModels": ["AMS 2 Pro (1)"], "accessoryFirmware": ["01.02.03.04"]},
            "packageStage": stage,
            "selectedMappingObservation": {"amsID": "AMS-A", "slotID": "A1", "materialType": "PLA", "nozzleRack": "Main",
                "hotendIdentifier": "R", "nozzleType": "Standard", "nozzleDiameterUM": 400},
            "optionsObservation": {"bedLeveling": "auto", "flowCalibration": "auto", "nozzleOffsetCalibration": "auto", "timelapse": False},
            "projectBinding": {"filamentIndex": 0, "projectFilamentGroup": 1, "logicalExtruder": 2, "nozzleGroup": 0,
                "plateSurface": "Textured PEI Plate", "useAMS": True},
            "reviewBinding": {"navigationRequestId": navigation, "stageRequestId": job["id"], "deviceCardCount": 1,
                "expectedSerialRouteVerified": True, "selectedPrinterLabelVerified": True, "selectedPrinterCandidateCount": 1,
                "sameLoadedArtifactVerified": True, "stageProcessBindingVerified": True, "reviewSettingsStable": True, "loadedFileBindingScope":"exact_preopen_file_and_continuous_same_review", "noSendPerformed": True},
            "physicalCapabilities": False, "mutationsEnabled": True, "artifactVerified": True, "targetIdentityVerified": True,
            "mappingQualified": False, "printerCommandsExecuted": 0}
        for path, value in self.changes:
            node = payload
            for key in path[:-1]:
                node = node[key]
            if value is DELETE:
                del node[path[-1]]
            else:
                node[path[-1]] = value
        if self.review_entered:
            self.review_entered.set()
            self.fixture.assertTrue(self.review_release.wait(2))
        if self.before_review_return:
            self.before_review_return()
        return {"version": 1, "requestId": navigation, "ok": True, "state": "succeeded", "result": payload}


DELETE = object()


class PreparedReviewBridgeTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.service.paired_client_id = None
        self.worker = BoundReviewWorker(self)
        self.supervisor = self.make_supervisor()
        self.supervisor.refresh()
        self.artifact, _ = self.upload()
        self.preparation_raw = self.body("prepare_print", artifact_id=self.artifact["artifact_id"], parameters={"plate_index": 1,
            "artifact_sha256": self.artifact["sha256"], "artifact_byte_count": self.artifact["byte_count"]})
        self.stage, _ = self.service.submit(self.preparation_raw)
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        self.service.request_reconciliation(self.stage["id"], json.dumps({"controller_id": self.controller_id,
            "session_id": self.service.session_id, "printer_id": "synthetic-printer"}).encode())
        self.assertEqual(self.supervisor.reconcile_next()["state"], "succeeded")
        self.worker.calls.clear()

    def make_supervisor(self, qualified=True, service=None):
        return WorkerSupervisor(service or self.service, self.worker, printer_id="synthetic-printer", printer_label="Synthetic H2C",
            qualified_commands=("refresh_status", "prepare_print"), adapter="connect", expected_printer_serial=SYNTHETIC_SERIAL,
            review_observation_qualified=qualified)

    def intent(self, **changes):
        return json.dumps({"schema_version": 1, "controller_id": self.controller_id, "session_id": self.service.session_id,
            "printer_id": "synthetic-printer", "artifact_id": self.artifact["artifact_id"],
            "parameters": {"artifact_sha256": self.artifact["sha256"], "artifact_byte_count": self.artifact["byte_count"],
                "plate_index": 1, "project_revision": 4}, **changes}).encode()

    def test_exact_resolved_stage_uses_one_helper_and_retains_missing_pairing_and_physical_blockers(self):
        review = self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])
        fields = self.worker.calls[0][1]["fields"]
        self.assertEqual(fields["stageRequestId"], self.stage["id"])
        self.assertEqual(fields["parameters"]["projectRevision"], 4)
        self.assertNotIn("artifactPath", fields)
        self.assertEqual(review["artifact"], {"artifact_id": self.artifact["artifact_id"], "sha256": self.artifact["sha256"],
            "byte_count": self.artifact["byte_count"], "plate_index": 1, "project_revision": 4})
        self.assertEqual(review["mapping"][0]["slot_id"], "A1")
        self.assertEqual(review["mapping"][0]["nozzle_diameter_um"], 400)
        self.assertEqual(review["options"]["plate_surface"], "Textured PEI Plate")
        self.assertEqual(review["options"]["bed_leveling"], "auto")
        self.assertIsNone(review["paired_client_id"])
        self.assertIsNone(review["observation"]["source_reported_at"])
        self.assertFalse(review["observation"]["qualified"])
        self.assertIn("paired_client_unqualified", review["blockers"])
        self.assertIn("material_mapping_unqualified", review["blockers"])
        self.assertIn("physical_hardware_acceptance_pending", review["blockers"])
        status = self.service.status()
        self.assertEqual(status["printer"]["state"], "unknown")
        self.assertIsNone(status["printer"]["cloud_connected"])
        self.assertFalse(any(v for k, v in status["capabilities"].items() if k not in ("refresh_status", "prepare_print")))
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 1)
        print_body = json.loads(self.intent()); print_body.pop("schema_version")
        print_body.update(id=str(uuid.uuid4()), kind="print", print_review={"schema_version": 1,
            "review_id": review["review_id"], "review_sha256": review["review_sha256"]})
        self.assertCode("capability_unavailable", lambda: self.service.submit(json.dumps(print_body).encode()))
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 1)
        self.assertEqual(self.service.get_print_review(review["review_id"]), review)
        generation = review["mapping"][0]["slot_generation"]
        review["mapping"][0]["slot_id"] = "changed"
        next_review = self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual(next_review["mapping"][0]["slot_generation"], generation)
        self.assertNotEqual(next_review["observation"]["id"], review["observation"]["id"])
        self.assertEqual(self.service.get_print_review(review["review_id"])["mapping"][0]["slot_id"], "A1")

    def test_missing_printer_observation_uses_trusted_retained_stage_then_one_actual_identity_helper(self):
        self.supervisor.unavailable("connect_about_hidden")
        status = self.service.status()
        self.assertTrue(status["worker"]["connected"])
        self.assertIsNone(status["printer"]); self.assertFalse(any(status["capabilities"].values()))
        self.assertCode("stale_printer_selection", lambda: self.service.resolved_preparation_for_review(self.intent(), self.supervisor.worker_id))
        self.assertCode("stale_printer_selection", lambda: self.service.resolved_preparation_for_review(
            self.intent(), self.supervisor.worker_id, trusted_printer_id="other"))
        review = self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])
        self.assertEqual(self.worker.calls[0][1]["fields"]["stageRequestId"], self.stage["id"])
        self.assertNotIn("artifactPath", self.worker.calls[0][1]["fields"])
        self.assertEqual(review["target"]["serial"], SYNTHETIC_SERIAL)
        self.assertEqual(review["target"]["printer_id"], "synthetic-printer")
        self.assertIsNone(review["paired_client_id"]); self.assertFalse(review["observation"]["qualified"])
        self.assertIn("physical_hardware_acceptance_pending", review["blockers"])
        self.assertEqual(self.service.status()["printer"]["state"], "unknown")
        self.assertIsNone(self.service.status()["printer"]["cloud_connected"])
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 1)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 1)

    def test_missing_printer_rejects_stale_worker_session_stage_and_absent_serial_proof(self):
        self.supervisor.unavailable("connect_about_hidden")
        worker = copy.deepcopy(self.service.worker)
        for change in ("target", "worker_id", "worker_age", "session", "uncertain", "origin", "serial"):
            with self.subTest(change=change):
                raw = self.intent()
                origin = self.service._preparation_origins[self.stage["id"]]
                if change == "target": self.service.worker["printer"] = {"id": "other"}
                elif change == "worker_id": self.service.worker["id"] = str(uuid.uuid4())
                elif change == "worker_age": self.clock.tick(16)
                elif change == "session": raw = self.intent(session_id=str(uuid.uuid4()))
                elif change == "uncertain": self.service.db.execute("UPDATE jobs SET state='uncertain' WHERE id=?", (self.stage["id"],))
                elif change == "origin": self.service._preparation_origins.clear()
                else: self.worker.changes = [(("deviceIdentity", "serialSHA256"), DELETE)]
                before = len(self.worker.calls)
                with self.assertRaises(ControllerError): self.supervisor.prepare_existing_print_review(raw)
                self.assertEqual(len(self.worker.calls) - before, 1 if change == "serial" else 0)
                self.assertIsNone(self.service.print_review_context)
                self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 0)
                if change == "worker_age": self.clock.tick(-16)
                self.service.worker = copy.deepcopy(worker)
                self.service._preparation_origins[self.stage["id"]] = origin
                self.service.db.execute("UPDATE jobs SET state='succeeded' WHERE id=?", (self.stage["id"],))
                self.worker.changes = []

    def test_validated_oldest_helper_proof_handles_aged_heartbeat_without_refreshing_expired_proof(self):
        self.supervisor.unavailable("connect_about_hidden")
        self.clock.tick(10)
        self.worker.before_review_return = lambda: self.clock.tick(8)
        review = self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual(review["observation"]["observed_at"], utc(self.clock.wall_time - 8))
        self.assertEqual(self.service.status()["printer"]["observed_at"], review["observation"]["observed_at"])
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.supervisor.unavailable("connect_about_hidden")
        self.worker.before_review_return = lambda: self.clock.tick(15)
        self.assertCode("print_review_observation_unqualified", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertIsNone(self.service.print_review_context); self.assertIsNone(self.service.status()["printer"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 1)

    def test_missing_target_changed_during_validated_helper_rejects_before_target_publication(self):
        self.supervisor.unavailable("connect_about_hidden")
        self.worker.before_review_return = lambda: self.service.worker.update(printer={"id": "other"})
        self.assertCode("stale_printer_selection", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertEqual(self.service.worker["printer"]["id"], "other")
        self.assertIsNone(self.service.print_review_context)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 0)
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])

    def test_every_helper_binding_and_authority_mismatch_clears_old_context_without_fallback(self):
        self.supervisor.prepare_existing_print_review(self.intent())
        old_context = copy.deepcopy(self.service.print_review_context)
        cases = [(("reviewBinding", "loadedFileBindingScope"), DELETE),
                 (("reviewBinding", "loadedFileBindingScope"), "hidden_file_directly_observed"),
                 (("packageStage", "candidateBasis"), "connectImportAttemptAndUniqueFilenameSummary"), ( ("physicalCapabilities",), True), (("printerCommandsExecuted",), 1), (("printerCommandsExecuted",), True),
            (("mappingQualified",), True), (("mutationsEnabled",), False), (("artifactVerified",), False), (("targetIdentityVerified",), False),
            (("processID",), 54321), (("processID",), True), (("observedAt",), utc(self.clock.wall_time - 15)),
            (("observedAt",), utc(self.clock.wall_time + 6)), (("adapter", "version"), "other"),
            (("deviceIdentity", "serialSHA256"), "0" * 64), (("deviceIdentity", "model"), "other"),
            (("deviceIdentity", "accessoryFirmware"), []), (("deviceIdentity", "unexpected"), "x"),
            (("packageStage", "artifactID"), str(uuid.uuid4())), (("packageStage", "artifactSHA256"), "0" * 64),
            (("packageStage", "artifactBytes"), True), (("packageStage", "stagedFilename"), "other.gcode.3mf"),
            (("packageStage", "sendImplemented"), True), (("packageStage", "openRequestDelivered"), True),
            (("packageStage", "acceptanceConfirmed"), True), (("packageStage", "reviewPresented"), False),
            (("packageStage", "unexpected"), True), (("selectedMappingObservation", "amsID"), "other"),
            (("selectedMappingObservation", "slotID"), "A2"), (("selectedMappingObservation", "materialType"), "PETG"),
            (("selectedMappingObservation", "hotendIdentifier"), "L"), (("selectedMappingObservation", "nozzleRack"), "other"),
            (("selectedMappingObservation", "nozzleType"), "other"), (("selectedMappingObservation", "nozzleDiameterUM"), 600),
            (("optionsObservation", "timelapse"), 0), (("optionsObservation", "bedLeveling"), "on"),
            (("optionsObservation", "flowCalibration"), "off"), (("optionsObservation", "nozzleOffsetCalibration"), "on"),
            (("projectBinding", "filamentIndex"), DELETE), (("projectBinding", "filamentIndex"), True),
            (("projectBinding", "projectFilamentGroup"), 2), (("projectBinding", "logicalExtruder"), 1),
            (("projectBinding", "nozzleGroup"), 256), (("projectBinding", "nozzleGroup"), False),
            (("projectBinding", "plateSurface"), "other"), (("projectBinding", "useAMS"), False),
            (("reviewBinding", "navigationRequestId"), str(uuid.uuid4())), (("reviewBinding", "stageRequestId"), str(uuid.uuid4())),
            (("reviewBinding", "deviceCardCount"), True), (("reviewBinding", "selectedPrinterCandidateCount"), 2),
            (("reviewBinding", "expectedSerialRouteVerified"), False), (("reviewBinding", "selectedPrinterLabelVerified"), False),
            (("reviewBinding", "sameLoadedArtifactVerified"), False), (("reviewBinding", "stageProcessBindingVerified"), False),
            (("reviewBinding", "reviewSettingsStable"), False), (("reviewBinding", "noSendPerformed"), False), (("unexpected",), True)]
        for path, value in cases:
            with self.subTest(path=path):
                self.service.print_review_context = copy.deepcopy(old_context)
                self.worker.changes = [(path, value)]
                before_calls = len(self.worker.calls)
                self.assertCode("print_review_observation_unqualified", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
                self.assertIsNone(self.service.print_review_context)
                self.assertEqual(len(self.worker.calls), before_calls + 1)
                self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 1)

    def test_origin_loss_wrong_session_unresolved_and_ambiguous_stages_never_call_helper(self):
        origin = self.service._preparation_origins[self.stage["id"]]
        self.service._preparation_origins.clear()
        self.assertCode("prepared_stage_unqualified", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.service._preparation_origins[self.stage["id"]] = origin
        self.assertCode("stale_controller_session", lambda: self.supervisor.prepare_existing_print_review(self.intent(session_id=str(uuid.uuid4()))))
        self.service.db.execute("UPDATE jobs SET state='uncertain' WHERE id=?", (self.stage["id"],))
        self.assertCode("prepared_stage_unresolved", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.service.db.execute("UPDATE jobs SET state='succeeded' WHERE id=?", (self.stage["id"],))
        second = json.loads(self.preparation_raw); second["id"] = str(uuid.uuid4())
        job, _ = self.service.submit(json.dumps(second).encode())
        claim = self.service.claim_next(self.supervisor.worker_id)
        self.service.mark_running(job["id"], claim["claim_token"])
        self.service.complete(job["id"], claim["claim_token"], "succeeded", bound_result(job))
        self.assertCode("prepared_stage_ambiguous", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertEqual(self.worker.calls, [])
        self.assertIsNone(self.service.print_review_context)

    def test_retained_database_rows_after_restart_cannot_infer_preparation_origin(self):
        other = ControllerService(self.root / "restarted-state", self.controller_id,
            clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)
        self.addCleanup(other.close)
        self.service.db.backup(other.db)
        supervisor = self.make_supervisor(service=other)
        supervisor.refresh(); self.worker.calls.clear()
        raw = json.loads(self.intent()); raw["session_id"] = other.session_id
        self.assertEqual(other._preparation_origins, {})
        self.assertCode("prepared_stage_unqualified", lambda: supervisor.prepare_existing_print_review(json.dumps(raw).encode()))
        self.assertEqual(self.worker.calls, [])

    def other_preparation(self, state="uncertain"):
        artifact, _ = self.upload()
        raw = json.loads(self.preparation_raw)
        raw.update(id=str(uuid.uuid4()), artifact_id=artifact["artifact_id"])
        raw["parameters"].update(artifact_sha256=artifact["sha256"], artifact_byte_count=artifact["byte_count"])
        job, _ = self.service.submit(json.dumps(raw).encode())
        self.service.db.execute("UPDATE jobs SET state=? WHERE id=?", (state, job["id"]))
        return self.service.get_job(job["id"])

    def test_read_only_review_preserves_other_uncertain_artifact_without_granting_dispatch(self):
        old = self.other_preparation()
        # Historical uncertainty must not be silently converted to success or
        # deleted merely because a different exact package can be inspected.
        self.service._preparation_origins.pop(old["id"])
        review = self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual(review["artifact"]["artifact_id"], self.artifact["artifact_id"])
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])
        self.assertEqual(self.service.get_job(old["id"]), old)
        self.assertIn("physical_hardware_acceptance_pending", review["blockers"])
        self.assertIsNone(self.service.supervised_print)
        # Exercise the unchanged guarded physical admission, with only its
        # adapter prerequisite supplied. It must reject before issuing authority.
        self.service.supervised_dispatch_authorize = True
        self.service.guarded_dispatch_validator = lambda *args: None
        self.assertCode("prepared_stage_unresolved", lambda: self.service._guarded_context(
            self.intent(), {}, self.supervisor.worker_id, self.supervisor.connect_process,
            self.service.get_job(self.stage["id"])))
        self.assertCode("prepared_stage_unresolved", lambda: self.service.resolved_preparation_for_review(
            self.intent(), self.supervisor.worker_id, trusted_printer_id="synthetic-printer"))
        self.assertEqual(self.service.get_job(old["id"]), old)

    def test_other_active_preparation_blocks_read_only_review(self):
        old = self.other_preparation()
        for state in ("accepted", "awaiting_execution", "running"):
            with self.subTest(state=state):
                self.service.db.execute("UPDATE jobs SET state=? WHERE id=?", (state, old["id"]))
                self.assertCode("prepared_stage_unresolved", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertEqual(self.worker.calls, [])

    def test_other_preparation_inspection_reservation_blocks_read_only_review(self):
        old = self.other_preparation()
        self.service.reconcile_pending = old["id"]
        self.assertCode("prepared_stage_unresolved", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.service.reconcile_pending = None
        self.service.reconcile_claim = (old["id"], "synthetic", self.clock.monotonic + 10)
        self.assertCode("prepared_stage_unresolved", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertEqual(self.worker.calls, [])

    def test_other_preparation_becoming_active_during_review_rejects_publication(self):
        old = self.other_preparation()
        self.worker.before_review_return = lambda: self.service.db.execute(
            "UPDATE jobs SET state='running' WHERE id=?", (old["id"],))
        self.assertCode("prepared_stage_unresolved", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertIsNone(self.service.print_review_context)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 0)
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])

    def test_other_inspection_queued_during_review_rejects_publication(self):
        old = self.other_preparation()
        self.worker.before_review_return = lambda: setattr(self.service, "reconcile_pending", old["id"])
        self.assertCode("prepared_stage_unresolved", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertIsNone(self.service.print_review_context)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 0)
        self.assertEqual(self.service.get_job(old["id"]), old)

    def test_changed_preparation_or_target_during_helper_is_rechecked_before_publication(self):
        origin = self.service._preparation_origins[self.stage["id"]]
        worker = copy.deepcopy(self.service.worker)
        for change in ("origin", "state", "target", "observation_expired"):
            with self.subTest(change=change):
                def mutate():
                    if change == "origin": self.service._preparation_origins[self.stage["id"]] = (self.controller_id, str(uuid.uuid4()))
                    elif change == "state": self.service.db.execute("UPDATE jobs SET state='uncertain' WHERE id=?", (self.stage["id"],))
                    elif change == "target": self.service.worker["printer"]["id"] = "other"
                    else: self.clock.tick(16)
                self.worker.before_review_return = mutate
                with self.assertRaises(ControllerError): self.supervisor.prepare_existing_print_review(self.intent())
                self.assertIsNone(self.service.print_review_context)
                self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 0)
                self.service._preparation_origins[self.stage["id"]] = origin
                self.service.db.execute("UPDATE jobs SET state='succeeded' WHERE id=?", (self.stage["id"],))
                if change == "observation_expired": self.clock.tick(-16)
                self.service.worker = copy.deepcopy(worker)

    def test_callback_busy_rejects_queue_and_background_operations_share_full_lock(self):
        self.worker.review_entered, self.worker.review_release = threading.Event(), threading.Event()
        outcomes, errors = [], []
        def review():
            try: outcomes.append(self.supervisor.prepare_existing_print_review(self.intent()))
            except BaseException as error: errors.append(error)
        first = threading.Thread(target=review); first.start()
        self.assertTrue(self.worker.review_entered.wait(2))
        with mock.patch("controller.server.supervisor.CONNECT_REVIEW_LOCK_WAIT",0.05):
            self.assertCode("print_review_worker_busy", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        background_started, background_finished = threading.Event(), threading.Event()
        def refresh():
            background_started.set()
            self.supervisor.refresh()
            background_finished.set()
        background = threading.Thread(target=refresh); background.start()
        self.assertTrue(background_started.wait(2))
        self.assertFalse(background_finished.wait(0.05))
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])
        self.worker.review_release.set()
        first.join(2); background.join(2)
        self.assertFalse(first.is_alive()); self.assertFalse(background.is_alive())
        self.assertEqual(errors, []); self.assertEqual(len(outcomes), 1)
        self.assertEqual([c[0] for c in self.worker.calls].count("prepareConnectReview"), 1)
        self.assertFalse(any(k in ("print", "submit", "stagePackage", "inspectStage") for k, _ in self.worker.calls))

    def test_default_disabled_gate_and_helper_failure_never_reuse_cached_review_context(self):
        self.supervisor.prepare_existing_print_review(self.intent())
        self.supervisor.review_observation_qualified = False
        before = len(self.worker.calls)
        self.assertCode("print_review_observation_unqualified", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertEqual(len(self.worker.calls), before); self.assertIsNone(self.service.print_review_context)
        self.assertFalse(self.make_supervisor(qualified=False).review_observation_qualified)
        self.supervisor.review_observation_qualified = True
        self.worker.before_review_return = lambda: (_ for _ in ()).throw(SupervisorError("worker_timeout"))
        self.assertCode("print_review_observation_unqualified", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertIsNone(self.service.print_review_context)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 1)

    def test_intent_and_strict_resolved_receipt_mismatches_never_call_helper(self):
        original = self.service.get_job(self.stage["id"])["result"]
        for key, value in (("artifact_id", str(uuid.uuid4())), ("artifact_sha256", "0" * 64),
                           ("artifact_byte_count", 1), ("requested_plate_index", 2),
                           ("stage_request_id", str(uuid.uuid4())), ("printer_id", "other"),
                           ("send_performed", True), ("review_presented", True)):
            with self.subTest(receipt=key):
                result = copy.deepcopy(original); result["details"][key] = value
                self.service.db.execute("UPDATE jobs SET result=? WHERE id=?", (json.dumps(result), self.stage["id"]))
                self.assertCode("artifact_binding_mismatch", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
                self.assertEqual(self.worker.calls, []); self.assertIsNone(self.service.print_review_context)
        self.service.db.execute("UPDATE jobs SET result=? WHERE id=?", (json.dumps(original), self.stage["id"]))
        body = json.loads(self.intent())
        for key, value in (("artifact_sha256", "0" * 64), ("artifact_byte_count", 1), ("plate_index", 2)):
            changed = copy.deepcopy(body); changed["parameters"][key] = value
            self.assertCode("artifact_binding_mismatch", lambda: self.supervisor.prepare_existing_print_review(json.dumps(changed).encode()))
        self.assertCode("stale_controller_session", lambda: self.supervisor.prepare_existing_print_review(self.intent(controller_id=str(uuid.uuid4()))))
        self.assertCode("stale_printer_selection", lambda: self.supervisor.prepare_existing_print_review(self.intent(printer_id="other")))
        self.assertEqual(self.worker.calls, [])

    def test_issuance_failure_after_context_publication_clears_context_without_retry(self):
        with mock.patch.object(self.service, "issue_print_review", side_effect=ControllerError("synthetic_issue_failure", 409)):
            self.assertCode("synthetic_issue_failure", lambda: self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertIsNone(self.service.print_review_context)
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0], 0)


class PreparedReviewConfigTests(unittest.TestCase):
    def test_local_qualification_is_boolean_default_false_and_requires_connect_preparation(self):
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "worker.json"
            config = {"executable": str(Path(folder) / "synthetic-worker"), "application": str(Path(folder) / "Synthetic.app"),
                "executable_sha256": "a" * 64, "printer_id": "synthetic", "printer_label": "Synthetic H2C",
                "adapter": "connect", "expectedPrinterSerial": SYNTHETIC_SERIAL, "prepare_print_qualified": True,
                "stage_root": str(Path(folder) / "stages")}
            def load(value):
                file.write_text(json.dumps(value)); file.chmod(0o600)
                return load_worker_config(file)
            self.assertFalse(load(config).get("review_observation_qualified", False))
            for flag in (False, True):
                self.assertIs(load({**config, "review_observation_qualified": flag})["review_observation_qualified"], flag)
            for flag in (1, None, "true"):
                with self.assertRaises(SupervisorError): load({**config, "review_observation_qualified": flag})
            no_prepare = {k: v for k, v in config.items() if k not in ("prepare_print_qualified", "stage_root")}
            with self.assertRaises(SupervisorError): load({**no_prepare, "review_observation_qualified": True})
            studio = {k: v for k, v in config.items() if k != "expectedPrinterSerial"}
            studio.update(adapter="studio", review_observation_qualified=True)
            with self.assertRaises(SupervisorError): load(studio)


class PreparedReviewHTTPTests(test_controller.HTTPTests):
    test_authentication_health_and_private_error = None
    test_tls_untrusted_certificate_is_rejected = None
    test_lengths_transfer_encoding_and_duplicate_ids = None
    test_https_artifact_and_job_roundtrip = None

    def test_existing_native_metadata_post_uses_trusted_callback_once_and_authenticates_first(self):
        calls = []
        def callback(raw):
            calls.append(raw)
            return {"schema_version": 1, "fixture": "metadata-only"}
        self.server.prepare_existing_print_review = callback
        raw = json.dumps({"schema_version": 1, "controller_id": self.controller_id, "session_id": self.service.session_id,
            "printer_id": "synthetic-printer", "artifact_id": str(uuid.uuid4()), "parameters": {"artifact_sha256": "b" * 64,
                "artifact_byte_count": 400, "plate_index": 1, "project_revision": 4}}).encode()
        headers = {"Content-Type": "application/json"}
        status, body = self.request("POST", "/v1/print-reviews", raw, headers)
        self.assertEqual(status, 201); self.assertEqual(body["review"]["fixture"], "metadata-only")
        self.assertEqual(calls, [raw])
        status, _ = self.request("POST", "/v1/print-reviews", raw, headers, token=False)
        self.assertEqual(status, 401); self.assertEqual(calls, [raw])
