"""Real service ledger/runtime/supervisor, synthetic reports and fake worker only."""
from datetime import datetime, timezone
import json
from pathlib import Path
import sqlite3
import tempfile
import threading
import unittest
import uuid

from controller.server.motion_control import MotionQualificationBinding
from controller.server.motion_runtime import MotionRuntime
from controller.server.service import ControllerError, ControllerService, utc
from controller.server.supervisor import SupervisorError, WorkerSupervisor
from controller.server.task_observation import TaskStreamReceipt


def uid(): return str(uuid.uuid4())
def clone(value): return json.loads(json.dumps(value))


class MotionWorker:
    adapter = "studio"
    motion_control = True
    def __init__(self, case):
        self.case, self.calls, self.capability_hook, self.input_hook = case, [], None, None
    def request(self, command, *, request_id=None, fields=None, cancel=None):
        case = self.case
        case.assertTrue(case.supervisor.operation_lock._is_owned())
        self.calls.append((command, request_id, clone(fields)))
        case.advance(.05)
        if command == "capabilities":
            if self.capability_hook: self.capability_hook()
            return {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded", "result": {
                "motionControlConfigured": True, "mutationsEnabled": False, "supportedCommands": ["home", "jog"]}}
        case.assertEqual(case.service.get_job(request_id)["state"], "running")
        if self.input_hook: return self.input_hook(command, request_id, fields)
        return case.response(command, request_id, fields)


class MotionServiceIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.now, self.wall, self.sequence = 100.0, 1_800_000_000.0, 0
        self.controller_id, self.connection_id = uid(), uid()
        self.service = self.new_service()
        self.addCleanup(lambda: self.service.close())
        self.worker, self.cancel = MotionWorker(self), threading.Event()
        self.supervisor = WorkerSupervisor(self.service, self.worker, printer_id="synthetic-printer",
            printer_label="Synthetic H2C", qualified_commands=("home", "jog"), cancel=self.cancel)
        self.qualification = MotionQualificationBinding(uid(), "02.08.02.61", 1598, 965,
            frozenset({"home"} | {a + s + str(n) for a in "xyz" for s in ("Minus", "Plus") for n in (1, 10)}))
        self.runtime = MotionRuntime(printer_id="synthetic-printer", verified_serial_sha256="a" * 64,
            expected_printer_label="Synthetic H2C", selection_generation=1, hardware_generation=2,
            worker=self.worker, qualification=self.qualification, enabled=True,
            wall=lambda: self.wall, monotonic=lambda: self.now)
        self.service.motion_controls = self.runtime
        self.runtime.model_restrictions = self.service.model_restrictions
        self.sink = self.runtime.sink_factory(self.connection_id, "a" * 64)
        self.publish_worker()
        self.receive()
        # Independent identity stream: removing the motion adapter must not
        # imply that the authenticated printer identity also disappeared.
        from test_controller import SyntheticAuthenticatedIdentityMonitor
        fixture = self
        class ClockView:
            @property
            def wall_time(self): return fixture.wall
            @property
            def monotonic(self): return fixture.now
        self.identity_monitor = SyntheticAuthenticatedIdentityMonitor(self.service, ClockView(), serial="a" * 64)
        self.identity_monitor.report()
        self.service._native_model_sink = self.identity_monitor
        self.addCleanup(self.identity_monitor.close)

    def new_service(self):
        return ControllerService(self.root / "state", self.controller_id, clock=lambda: self.now, wall=lambda: self.wall)
    def advance(self, seconds):
        self.now += seconds; self.wall += seconds
    def publish_worker(self, *, state="idle", cloud=True, printer="synthetic-printer", home=True, jog=True,
                       serial="a" * 64, include_identity=True, identity_source="connect_selected_device_ui"):
        selected = {"id": printer, "name": "Synthetic H2C", "state": state,
                    "cloud_connected": cloud, "observed_at": utc(self.wall)}
        if include_identity:
            selected["identity"] = {"schema_version": 1, "serial_sha256": serial, "source": identity_source}
        self.service.worker_update(self.supervisor.worker_id, {"home": home, "jog": jog}, selected)
    def receive(self, **changes):
        self.sequence += 1
        fields = {"command": "push_status", "printer_type": "O1C2", "home_flag": 131079, "gcode_state": "IDLE", "upgrade_state": {"dis_state": 0}, **changes}
        self.sink.receive(json.dumps({"print": fields}).encode(),
            TaskStreamReceipt(self.connection_id, "a" * 64, self.sequence, self.wall, self.now))
    def reconnect(self):
        self.connection_id, self.sequence = uid(), 0
        self.sink = self.runtime.sink_factory(self.connection_id, "a" * 64)
        self.receive()
    def raw(self, kind="jog", parameters=None, **extra):
        if kind in ("home", "jog") and self.service.motion_controls is not None and "motion_review" not in extra:
            status = self.service.status()["motion_control"]
            if status is not None:
                extra["motion_review"] = {key: status[key] for key in ("schema_version", "provider_id", "adapter_session_id",
                    "selection_generation", "hardware_generation", "snapshot_id")}
        return json.dumps({"id": uid(), "kind": kind, "printer_id": "synthetic-printer",
            "controller_id": self.controller_id, "session_id": self.service.session_id,
            "parameters": parameters or ({"axes": ["x", "y", "z"]} if kind == "home" else {"axis": "x", "distance_mm": 1}), **extra}).encode()
    def response(self, command, request_id, fields):
        context = clone(fields["motionContext"])
        if context["homeFlag"] is None: del context["homeFlag"]
        intent = {"command": command}
        if command == "jog": intent.update(axis=fields["parameters"]["axis"], distanceMM=int(fields["parameters"]["distance_mm"]))
        observation = {"schemaVersion": 1, "requestID": request_id, "printerID": fields["printerId"], "context": context,
            "intent": intent, "qualificationID": self.qualification.qualification_id,
            "identity": {"processID": 123, "processStartedAt": 1_700_000_000, "windowID": 42,
                "windowFrame": [[0, 30], [1598, 965]], "applicationVersion": "02.08.02.61"},
            "beforeSnapshotID": uid(), "afterSnapshotID": uid(),
            "observedAt": datetime.fromtimestamp(self.wall, timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
            "inputAttempts": 2 if command == "home" else 1, "outcome": "requested", "physicalOutcome": "unobserved", "selectedSerialSHA256": "a" * 64}
        return {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded", "result": {
            "evidence": "motion_requested", "motionControlConfigured": True, "mutationsEnabled": False, "motion": observation}}
    def input_calls(self): return [call for call in self.worker.calls if call[0] in ("home", "jog")]
    def run_success(self, kind):
        job, created = self.service.submit(self.raw(kind))
        self.assertTrue(created)
        bound = self.service.motion_binding(job["id"])
        before = (bound.parameters_json, bound.context_json, bound.admitted_at, bound.admitted_uptime)
        result = self.supervisor.run_next()
        self.assertEqual(result["state"], "delivered")
        self.assertEqual(result["result"]["evidence"], "motion_requested")
        self.assertEqual(result["result"]["details"]["physicalOutcome"], "unobserved")
        self.assertEqual(len(self.input_calls()), 1)
        self.assertIsNone(self.supervisor.run_next())
        retained = self.service.motion_binding(job["id"])
        self.assertEqual((retained.parameters_json, retained.context_json, retained.admitted_at, retained.admitted_uptime), before)
        self.assertNotIn("motionContext", result)
        self.assertTrue(self.service.status()["capabilities"][kind])
        self.assertIsNone(result["error"])
        self.assertEqual(len(self.input_calls()), 1)

    def test_jog_real_submit_claim_supervisor_complete_preserves_physical_unknown(self): self.run_success("jog")
    def test_home_real_submit_claim_supervisor_complete_preserves_physical_unknown(self): self.run_success("home")

    def test_connect_primary_routes_only_bound_motion_to_separate_studio_worker(self):
        class ConnectPrimary:
            adapter = "connect"
            def __init__(self): self.calls = []
            def request(self, command, **fields):
                self.calls.append(command)
                raise AssertionError("Motion must not enter the Connect primary")
        primary = ConnectPrimary()
        self.supervisor = WorkerSupervisor(self.service, primary, printer_id="synthetic-printer",
            printer_label="Synthetic H2C", adapter="connect", expected_printer_serial="SYNTHETIC12345",
            qualified_commands=("refresh_status", "prepare_print"), cancel=self.cancel)
        self.publish_worker()
        self.reconnect()
        self.run_success("jog")
        self.assertEqual(primary.calls, [])
        self.assertEqual(self.supervisor.qualified_commands, frozenset({"refresh_status", "prepare_print"}))
        self.assertIs(self.runtime.get_adapter().worker, self.worker)

    def test_missing_current_ui_serial_identity_disables_motion_and_rejects_submit(self):
        raw = self.raw()
        self.publish_worker(include_identity=False)
        status = self.service.status()
        self.assertIsNone(status["motion_control"])
        self.assertFalse(status["capabilities"]["home"])
        self.assertFalse(status["capabilities"]["jog"])
        with self.assertRaisesRegex(ControllerError, "motion_control_unavailable"):
            self.service.submit(raw)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
        self.assertEqual(self.worker.calls, [])

    def test_same_id_and_label_with_wrong_ui_serial_cannot_bind_motion(self):
        raw = self.raw()
        self.publish_worker(serial="b" * 64)
        status = self.service.status()
        self.assertEqual(status["printer"]["id"], "synthetic-printer")
        self.assertEqual(status["printer"]["name"], "Synthetic H2C")
        self.assertIsNone(status["motion_control"])
        self.assertFalse(status["capabilities"]["home"])
        self.assertFalse(status["capabilities"]["jog"])
        with self.assertRaisesRegex(ControllerError, "motion_control_unavailable"):
            self.service.submit(raw)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
        self.assertEqual(self.worker.calls, [])

    def test_only_existing_trusted_ui_identity_sources_are_accepted(self):
        for source in ("connect_selected_device_ui", "connect_about_ui", "connect_print_review_ui"):
            self.publish_worker(identity_source=source)
            self.assertIsNotNone(self.service.status()["motion_control"])
            self.assertTrue(self.service.status()["capabilities"]["jog"])
        with self.assertRaisesRegex(ControllerError, "invalid_printer_snapshot"):
            self.publish_worker(identity_source="configured_printer_label")
        self.assertEqual(self.worker.calls, [])

    def test_ui_identity_loss_during_capability_read_blocks_input_boundary(self):
        self.service.submit(self.raw())
        self.worker.capability_hook = lambda: self.publish_worker(include_identity=False)
        self.assertEqual(self.supervisor.run_next()["state"], "failed")
        self.assertEqual(self.input_calls(), [])
        self.assertFalse(self.service.status()["capabilities"]["jog"])

    def test_motion_requires_fresh_identity_and_no_known_busy_conflict(self):
        self.assertTrue(self.service.status()["capabilities"]["jog"])
        self.assertEqual(self.worker.calls, [])
        for change in ({"state": "printing"}, {"state": "paused"}, {"state": "finished"}, {"state": "failed"}, {"printer": "different"}):
            self.publish_worker(**change)
            self.assertFalse(self.service.status()["capabilities"]["jog"])
            with self.assertRaises(ControllerError): self.service.submit(self.raw())
            self.publish_worker(); self.reconnect()
        self.advance(16)
        self.assertFalse(self.service.status()["capabilities"]["home"])
        self.assertEqual(self.input_calls(), [])

    def test_local_motion_accepts_unknown_cloud_and_distinct_reviewed_intents(self):
        self.publish_worker(state="unknown", cloud=None, home=False, jog=False)
        self.assertTrue(self.service.status()["capabilities"]["jog"])
        first, _ = self.service.submit(self.raw())
        with self.assertRaisesRegex(ControllerError, "printer_action_pending"):
            self.service.submit(self.raw())
        self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        second, _ = self.service.submit(self.raw())
        self.assertNotEqual(first["id"], second["id"])
        self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        self.assertEqual(len(self.input_calls()), 2)
        self.assertIsNone(self.service.status()["printer"]["cloud_connected"])
        for item in (first, second):
            saved = self.service.get_job(item["id"])
            self.assertEqual(saved["result"]["details"]["physicalOutcome"], "unobserved")
            self.assertIsNone(saved["error"])

    def test_motion_readiness_does_not_relax_generic_print_cloud_gate(self):
        self.publish_worker(state="idle", cloud=None)
        self.service.worker["capabilities"]["print"] = True
        self.assertTrue(self.service.status()["capabilities"]["jog"])
        with self.assertRaisesRegex(ControllerError, "cloud_state_unverified"):
            self.service._ready("print", "synthetic-printer")

    def test_uncertain_print_or_drying_fences_manual_motion_even_with_unknown_cloud(self):
        raw = self.raw()
        job, _ = self.service.submit(raw)
        for kind in ("print", "ams_dry_start"):
            self.service.db.execute("UPDATE jobs SET kind=?,state='uncertain' WHERE id=?", (kind, job["id"]))
            self.publish_worker(state="unknown", cloud=None, home=False, jog=False)
            self.assertFalse(self.service.status()["capabilities"]["jog"])
            with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
                self.service.submit(self.raw())
        self.assertEqual(self.input_calls(), [])

    def test_missing_or_wrong_observed_studio_serial_is_uncertain_never_delivered(self):
        self.service.submit(self.raw())
        def wrong_serial(command, request_id, fields):
            response = self.response(command, request_id, fields)
            response["result"]["motion"]["selectedSerialSHA256"] = "b" * 64
            return response
        self.worker.input_hook = wrong_serial
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
            self.service.submit(self.raw())
        self.assertEqual(len(self.input_calls()), 1)

    def test_specific_pre_input_rejections_report_actionable_not_sent_codes(self):
        self.worker.expected_sha = "c" * 64
        for code, expected in (("motionHomeDialogAlreadyOpen", "motion_studio_home_dialog_open"),
                               ("unexpectedWindowCount", "motion_studio_window_obstructed"),
                               ("modalWindowPresent", "motion_studio_window_obstructed"),
                               ("motionContextStale", "motion_context_stale"),
                               ("eventPostingPermissionRequired", "motion_mac_permission_required"),
                               ("applicationNotRunning", "motion_studio_not_running")):
            with self.subTest(code=code):
                self.worker.input_hook = lambda command, request_id, fields: {
                    "version": 1, "requestId": request_id, "ok": False, "state": "failed", "error": code}
                job, _ = self.service.submit(self.raw("home"))
                finished = self.supervisor.run_next()
                self.assertEqual(finished["state"], "failed")
                self.assertEqual(finished["error"]["code"], expected)
                row = self.service.db.execute("SELECT body FROM job_motion_worker_outcomes WHERE job=?", (job["id"],)).fetchone()
                self.assertEqual(json.loads(row["body"])["reply"]["error"], code)

    def test_actual_pre_actuator_guard_errors_are_failed_and_durably_diagnosed(self):
        self.worker.expected_sha = "c" * 64
        for code in ("unverifiedAction", "ambiguousStagedInstance", "stagedInstanceChanged",
                     "stageProcessStartUnavailable", "stageProcessExecutableMismatch", "stageProcessSignatureInvalid"):
            with self.subTest(code=code):
                self.worker.input_hook = lambda command, request_id, fields: {
                    "version": 1, "requestId": request_id, "ok": False, "state": "failed", "error": code}
                raw = self.raw("home"); job, _ = self.service.submit(raw)
                finished = self.supervisor.run_next()
                self.assertEqual(finished["state"], "failed")
                self.assertEqual(finished["error"]["code"], "motion_worker_rejected")
                row = self.service.db.execute("SELECT body FROM job_motion_worker_outcomes WHERE job=?", (job["id"],)).fetchone()
                receipt = json.loads(row["body"])
                self.assertEqual(receipt["worker_sha256"], self.worker.expected_sha)
                self.assertEqual(receipt["serial_sha256"], "a" * 64)
                self.assertEqual((receipt["job_id"], receipt["kind"]), (job["id"], "home"))
                self.assertEqual(receipt["reply"]["error"], code)
                self.assertTrue(receipt["reply"]["correlated"])
                self.assertFalse(receipt["reply"]["result_present"])
                calls = len(self.input_calls())
                self.assertFalse(self.service.submit(raw)[1])
                self.assertIsNone(self.supervisor.run_next())
                self.assertEqual(len(self.input_calls()), calls)

    def test_reply_receipt_is_recorded_before_classification_and_cannot_be_overwritten(self):
        adapter = self.runtime.get_adapter(); original = adapter._result
        def classify(response, bound, fields, started):
            self.assertIsNotNone(self.service.db.execute(
                "SELECT 1 FROM job_motion_worker_outcomes WHERE job=?", (bound.job_id,)).fetchone())
            with self.assertRaisesRegex(ControllerError, "motion_outcome_already_recorded"):
                self.service.record_motion_worker_outcome(bound.job_id, self.service.claims[bound.job_id][0],
                    response, worker_sha256=None)
            return original(response, bound, fields, started)
        adapter._result = classify
        job, _ = self.service.submit(self.raw())
        self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        row = self.service.db.execute("SELECT body FROM job_motion_worker_outcomes WHERE job=?", (job["id"],)).fetchone()
        receipt = json.loads(row["body"])
        self.assertTrue(receipt["reply"]["context_matches"])
        self.assertTrue(receipt["reply"]["serial_matches"])
        self.assertEqual(receipt["reply"]["input_attempts"], 1)
        held = row["body"]
        with self.assertRaises(ControllerError):
            self.service.record_motion_worker_outcome(job["id"], "retired", {}, worker_sha256=None)
        self.assertEqual(self.service.db.execute("SELECT body FROM job_motion_worker_outcomes WHERE job=?",
            (job["id"],)).fetchone()["body"], held)
        self.service.close(); self.service = self.new_service()
        self.assertEqual(self.service.db.execute("SELECT body FROM job_motion_worker_outcomes WHERE job=?",
            (job["id"],)).fetchone()["body"], held)

    def test_unknown_reply_text_is_not_persisted_and_still_fences_motion(self):
        self.worker.input_hook = lambda command, request_id, fields: {"version": 1, "requestId": request_id,
            "ok": False, "state": "failed", "error": "arbitrary-private-text-must-not-be-retained",
            "result": {"arbitrary-private-key": "arbitrary-private-value"}}
        job, _ = self.service.submit(self.raw())
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        row = self.service.db.execute("SELECT body FROM job_motion_worker_outcomes WHERE job=?", (job["id"],)).fetchone()
        self.assertNotIn("arbitrary-private", row["body"])
        self.assertLessEqual(len(row["body"].encode()), 4096)
        receipt = json.loads(row["body"])
        self.assertEqual(receipt["reply"]["error"], "unrecognized_worker_error")
        self.assertEqual(receipt["reply"]["unknown_result_fields"], 1)
        with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
            self.service.submit(self.raw())

    def test_receipt_storage_failure_preserves_uncertainty_and_never_replays(self):
        self.service.db.execute("CREATE TEMP TRIGGER fail_motion_receipt BEFORE INSERT ON job_motion_worker_outcomes "
            "BEGIN SELECT RAISE(ABORT,'synthetic'); END")
        self.worker.input_hook = lambda command, request_id, fields: {
            "version": 1, "requestId": request_id, "ok": False, "state": "failed", "error": "unverifiedAction"}
        raw = self.raw(); job, _ = self.service.submit(raw)
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        self.assertFalse(self.service.submit(raw)[1])
        self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(len(self.input_calls()), 1)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_motion_worker_outcomes").fetchone()[0], 0)

    def test_actual_selected_ui_serial_change_retires_source_and_old_review(self):
        original = self.raw()
        self.publish_worker(serial="b" * 64)
        self.assertIsNone(self.runtime.get_adapter())
        self.publish_worker()
        self.assertIsNone(self.service.status()["motion_control"])
        self.reconnect()
        with self.assertRaisesRegex(ControllerError, "motion_review_changed"):
            self.service.submit(original)
        self.assertEqual(self.input_calls(), [])

    def test_no_runtime_adds_no_capability_and_absent_binding_legacy_shape_is_unchanged(self):
        self.runtime.close(); self.service.motion_controls = None
        self.publish_worker(home=False, jog=False)
        self.assertIsNone(self.service.status()["motion_control"])
        self.assertFalse(self.service.status()["capabilities"]["home"])
        self.publish_worker()
        job, _ = self.service.submit(self.raw())
        self.assertIsNone(self.service.motion_binding(job["id"]))

    def test_http_cannot_author_binding_and_failed_factory_rolls_back(self):
        with self.assertRaises(ControllerError): self.service.submit(self.raw(motion_context={"homeFlag": 7}))
        self.runtime.context_factory = lambda *_: (_ for _ in ()).throw(ValueError("synthetic"))
        with self.assertRaises(ControllerError): self.service.submit(self.raw())
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_motion_bindings").fetchone()[0], 0)
        self.assertEqual(self.worker.calls, [])

    def test_binding_insert_failure_rolls_back_job_in_same_transaction(self):
        self.service.db.execute("CREATE TEMP TRIGGER fail_motion BEFORE INSERT ON job_motion_bindings BEGIN SELECT RAISE(ABORT,'synthetic'); END")
        with self.assertRaises(sqlite3.IntegrityError): self.service.submit(self.raw())
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
        self.assertEqual(self.service.deadlines, {})

    def test_duplicate_submit_keeps_original_binding_and_cannot_replay(self):
        raw = self.raw()
        job, _ = self.service.submit(raw)
        original = self.service.motion_binding(job["id"])
        self.advance(.5); self.receive()
        duplicate, created = self.service.submit(raw)
        self.assertFalse(created); self.assertEqual(duplicate["id"], job["id"])
        self.assertEqual(self.service.motion_binding(job["id"]), original)
        self.supervisor.run_next()
        self.assertFalse(self.service.submit(raw)[1])
        self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(len(self.input_calls()), 1)

    def test_cancel_before_input_consumes_no_physical_action(self):
        job, _ = self.service.submit(self.raw())
        self.cancel.set()
        self.assertEqual(self.supervisor.run_next()["state"], "failed")
        self.assertEqual(self.input_calls(), [])
        self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(self.service.get_job(job["id"])["error"]["code"], "motion_cancelled")

    def test_cancel_after_possible_input_stays_uncertain_without_retry(self):
        self.service.submit(self.raw())
        def cancel_after(command, request_id, fields):
            self.cancel.set()
            return self.response(command, request_id, fields)
        self.worker.input_hook = cancel_after
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        self.assertEqual(len(self.input_calls()), 1)
        self.assertIsNone(self.supervisor.run_next())

    def test_lost_worker_response_is_uncertain_without_retry(self):
        self.service.submit(self.raw())
        self.worker.input_hook = lambda *_: (_ for _ in ()).throw(SupervisorError("worker_timeout"))
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        self.assertEqual(len(self.input_calls()), 1)
        self.assertIsNone(self.supervisor.run_next())

    def test_reconnect_cannot_rebind_existing_job_to_new_provider(self):
        job, _ = self.service.submit(self.raw())
        original = self.service.motion_binding(job["id"])
        self.connection_id = uid(); self.sequence = 0
        self.sink = self.runtime.sink_factory(self.connection_id, "a" * 64)
        self.advance(.1); self.receive()
        result = self.supervisor.run_next()
        self.assertEqual(result["state"], "failed")
        self.assertEqual(self.input_calls(), [])
        self.assertEqual(self.service.motion_binding(job["id"]), original)

    def test_runtime_removed_after_acceptance_never_uses_generic_path(self):
        self.service.submit(self.raw())
        self.runtime.close(); self.service.motion_controls = None
        self.assertEqual(self.supervisor.run_next()["state"], "failed")
        self.assertEqual(self.worker.calls, [])

    def test_changed_context_during_capability_read_blocks_actual_input(self):
        self.service.submit(self.raw())
        self.worker.capability_hook = lambda: self.receive(home_flag=0)
        self.assertEqual(self.supervisor.run_next()["state"], "failed")
        self.assertEqual(self.input_calls(), [])

    def test_original_source_lease_expires_despite_identical_new_reports(self):
        job, _ = self.service.submit(self.raw())
        self.assertLessEqual(self.service.deadlines[job["id"]] - self.now, 15)
        self.advance(16); self.receive(); self.publish_worker()
        self.assertIsNone(self.supervisor.run_next())
        result = self.service.get_job(job["id"])
        self.assertEqual(result["state"], "failed"); self.assertEqual(result["error"]["code"], "queue_expired")
        self.assertEqual(self.input_calls(), [])

    def test_restart_retires_accepted_binding_without_replay(self):
        job, _ = self.service.submit(self.raw())
        self.service.close(); self.service = self.new_service()
        self.assertEqual(self.service.get_job(job["id"])["state"], "failed")
        with self.assertRaises(ControllerError): self.service.motion_binding(job["id"])
        self.assertEqual(self.input_calls(), [])

    def test_corrupt_or_old_binding_metadata_fails_before_input(self):
        job, _ = self.service.submit(self.raw())
        row = self.service.db.execute("SELECT binding FROM job_motion_bindings WHERE job=?", (job["id"],)).fetchone()
        metadata = json.loads(row["binding"]); del metadata["admitted_uptime"]
        self.service.db.execute("UPDATE job_motion_bindings SET binding=? WHERE job=?", (json.dumps(metadata), job["id"]))
        self.assertEqual(self.supervisor.run_next()["state"], "failed")
        self.assertEqual(self.input_calls(), [])

    def test_existing_uncertain_physical_fence_is_not_weakened(self):
        raw = self.raw()
        job, _ = self.service.submit(raw)
        self.worker.input_hook = lambda *_: (_ for _ in ()).throw(SupervisorError("worker_timeout"))
        self.supervisor.run_next()
        with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
            self.service.submit(self.raw("home"))
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")

    def test_configured_motion_requires_known_issued_review(self):
        body = json.loads(self.raw())
        del body["motion_review"]
        with self.assertRaisesRegex(ControllerError, "invalid_motion_review"):
            self.service.submit(json.dumps(body).encode())
        body = json.loads(self.raw())
        body["motion_review"]["snapshot_id"] = uid()
        with self.assertRaisesRegex(ControllerError, "motion_review_expired"):
            self.service.submit(json.dumps(body).encode())
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
        self.assertEqual(self.worker.calls, [])

    def test_issued_review_cannot_silently_substitute_new_connection_at_post(self):
        raw = self.raw()
        self.connection_id = uid(); self.sequence = 0
        self.sink = self.runtime.sink_factory(self.connection_id, "a" * 64)
        self.advance(.1); self.receive()
        with self.assertRaisesRegex(ControllerError, "motion_review_changed"):
            self.service.submit(raw)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
        self.assertEqual(self.worker.calls, [])

    def test_selection_or_hardware_generation_change_between_get_and_post_rejects(self):
        for generations in ((2, 2), (2, 3)):
            raw = self.raw()
            self.runtime.set_generations(selection_generation=generations[0], hardware_generation=generations[1])
            self.connection_id = uid(); self.sequence = 0
            self.sink = self.runtime.sink_factory(self.connection_id, "a" * 64)
            self.advance(.1); self.receive()
            with self.assertRaisesRegex(ControllerError, "motion_review_changed"):
                self.service.submit(raw)
        self.assertEqual(self.input_calls(), [])

    def test_current_homing_semantics_cannot_replace_issued_review(self):
        raw = self.raw()
        self.advance(.1); self.receive(home_flag=3)  # X is still homed; semantics nevertheless changed.
        with self.assertRaisesRegex(ControllerError, "motion_review_changed"):
            self.service.submit(raw)
        self.assertEqual(self.input_calls(), [])

    def test_old_issued_review_expires_even_when_new_same_values_are_fresh(self):
        raw = self.raw()
        self.advance(16); self.receive(); self.publish_worker()
        with self.assertRaisesRegex(ControllerError, "motion_review_expired"):
            self.service.submit(raw)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
        self.assertEqual(self.input_calls(), [])

    def test_same_snapshot_get_never_renews_issued_deadline(self):
        self.raw()
        key, original = next(iter(self.service._issued_motion_reviews.items()))
        self.advance(5); self.service.status()
        self.assertEqual(self.service._issued_motion_reviews[key], original)
        self.advance(9); self.service.status()
        self.assertEqual(self.service._issued_motion_reviews[key]["deadline"], 115)

    def test_changed_issued_snapshot_is_tombstoned_even_if_original_facts_return(self):
        original_status = self.runtime.status
        for change in ("home_flags", "observed_at", "actions"):
            self.advance(.1); self.receive()
            raw = self.raw()
            altered = clone(original_status())
            if change == "home_flags": altered[change] = 3
            elif change == "observed_at": altered[change] = utc(self.wall + .1)
            else: altered[change]["home"] = False
            self.runtime.status = lambda: clone(altered)
            self.assertIsNone(self.service.status()["motion_control"])
            self.runtime.status = original_status
            self.publish_worker()
            self.assertIsNone(self.service.status()["motion_control"])
            with self.assertRaisesRegex(ControllerError, "motion_review_expired"):
                self.service.submit(raw)
        self.advance(.1); self.receive()
        self.assertIsNotNone(self.service.status()["motion_control"])
        self.assertEqual(self.worker.calls, [])

    def test_successful_review_retains_issued_context_across_equivalent_new_report(self):
        raw = self.raw()
        issued = next(iter(self.service._issued_motion_reviews.values()))["context"]
        self.advance(3); self.receive()
        latest_snapshot = self.runtime.status()["snapshot_id"]
        job, _ = self.service.submit(raw)
        bound = self.service.motion_binding(job["id"])
        self.assertEqual(bound.context_json, issued)
        self.assertNotEqual(json.loads(issued)["snapshotID"], latest_snapshot)
        self.assertEqual(self.service.deadlines[job["id"]], 115)
        self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        self.assertEqual(len(self.input_calls()), 1)

    def test_motion_review_uuid_case_is_normalized_but_extra_or_fake_timestamps_reject(self):
        body = json.loads(self.raw())
        for key in ("provider_id", "adapter_session_id", "snapshot_id"):
            body["motion_review"][key] = body["motion_review"][key].upper()
        job, _ = self.service.submit(json.dumps(body).encode())
        self.assertIsNotNone(self.service.motion_binding(job["id"]))
        self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        for changed in ({"observed_at": utc(self.wall)}, {"hardware_generation": True}, {"selection_generation": 2**53}):
            other = json.loads(self.raw())
            other["motion_review"].update(changed)
            with self.assertRaisesRegex(ControllerError, "invalid_motion_review"):
                self.service.submit(json.dumps(other).encode())


if __name__ == "__main__": unittest.main()
