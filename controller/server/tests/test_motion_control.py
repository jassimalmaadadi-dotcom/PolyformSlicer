"""Synthetic reports/worker only; real temporary ControllerService ledger."""
from dataclasses import replace
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import tempfile
import threading
import unittest
import uuid

from controller.server.motion_control import (MotionControlAdapter, MotionError, MotionQualificationBinding,
                                            MotionReportProvider, validate_service_result)
from controller.server.service import ControllerError, ControllerService, utc
from controller.server.supervisor import WorkerProcess
from controller.server.task_observation import TaskStreamReceipt


def identifier(): return str(uuid.uuid4())
def copy(value): return json.loads(json.dumps(value))


class SyntheticWorker:
    adapter = "studio"

    def __init__(self, case):
        self.case, self.calls = case, []
        self.configured = True
        self.capability_hook = self.action_hook = None

    def request(self, command, *, request_id=None, fields=None, cancel=None):
        self.calls.append((command, request_id, copy(fields)))
        self.case.advance(0.05)
        if command == "capabilities":
            if self.capability_hook: self.capability_hook()
            return {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded", "result": {
                "motionControlConfigured": self.configured, "supportedCommands": ["jog", "home"], "mutationsEnabled": False}}
        self.case.assertEqual(self.case.service.get_job(request_id)["state"], "running")
        response = self.case.worker_response(command, request_id, fields)
        return self.action_hook(response) if self.action_hook else response


class MotionControlTests(unittest.TestCase):
    def attach_synthetic_identity(self):
        from test_controller import SyntheticAuthenticatedIdentityMonitor
        previous = getattr(self, "identity_monitor", None)
        if previous is not None: previous.close()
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


    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.now, self.wall = 100.0, 1_800_000_000.0
        self.controller_id, self.connection_id = identifier(), identifier()
        self.service = ControllerService(self.root / "state", self.controller_id, clock=lambda: self.now, wall=lambda: self.wall)
        self.addCleanup(lambda: self.service.close())
        self.attach_synthetic_identity()
        self.service.worker_update("synthetic-worker", {"jog": True, "home": True}, {
            "id": "synthetic-printer", "name": "Synthetic H2C", "state": "idle", "observed_at": utc(self.wall), "cloud_connected": True,
            "identity": {"schema_version": 1, "serial_sha256": "a" * 64, "source": "connect_selected_device_ui"}})
        self.reports = self.provider()
        self.receive({"home_flag": 7, "gcode_state": "IDLE", "upgrade_state": {"dis_state": 0}})
        self.qualification = MotionQualificationBinding(identifier(), "02.08.02.61", 1598, 965,
            frozenset({"home"} | {axis + sign + str(n) for axis in "xyz" for sign in ("Minus", "Plus") for n in (1, 10)}))
        self.worker, self.cancel = SyntheticWorker(self), threading.Event()
        self.adapter = self.make_adapter()

    def provider(self, **changes):
        return MotionReportProvider(**{"printer_id": "synthetic-printer", "verified_serial_sha256": "a" * 64,
            "session_id": self.connection_id, "selection_generation": 2, "hardware_generation": 4,
            "wall": lambda: self.wall, "monotonic": lambda: self.now, **changes})

    def make_adapter(self, **changes):
        return MotionControlAdapter(**{"worker": self.worker, "reports": self.reports,
            "expected_printer_label": "Synthetic H2C", "qualification": self.qualification,
            "enabled": True, "wall": lambda: self.wall, "monotonic": lambda: self.now, **changes})

    def advance(self, seconds):
        self.now += seconds; self.wall += seconds

    def receipt(self, sequence=None):
        return TaskStreamReceipt(self.connection_id, self.reports.serial_sha256, sequence or (1 if self.reports._last is None else self.reports._last.sequence + 1), self.wall, self.now)

    def receive(self, fields):
        receipt = self.receipt()
        payload = json.dumps({"print": {"command": "push_status", **fields}}).encode()
        self.reports.receive(payload, receipt)
        return payload, receipt

    def claim(self, kind="jog", values=None):
        values = values or ({"axes": ["x", "y", "z"]} if kind == "home" else {"axis": "x", "distance_mm": 1})
        body = {"id": identifier(), "controller_id": self.controller_id, "session_id": self.service.session_id,
                "kind": kind, "printer_id": "synthetic-printer", "parameters": values}
        job = self.service.submit(json.dumps(body).encode())[0]
        bound = self.adapter.bind_job(self.service, job)
        self.service.db.execute("INSERT INTO job_motion_bindings VALUES(?,?,?,?)", (job["id"], *self.service._motion_binding_record(bound, job)))
        return self.service.claim_next("synthetic-worker"), bound

    def execute(self, claim=None, bound=None, adapter=None):
        if claim is None: claim, bound = self.claim()
        return (adapter or self.adapter).execute_claim(self.service, claim["job"], claim["claim_token"], bound, cancel=self.cancel)

    def worker_response(self, command, request_id, fields):
        context = copy(fields["motionContext"])
        if context["homeFlag"] is None: del context["homeFlag"]  # Actual Swift optional encoding.
        intent = {"command": command}
        if command == "jog": intent.update(axis=fields["parameters"]["axis"], distanceMM=int(fields["parameters"]["distance_mm"]))
        motion = {"schemaVersion": 1, "requestID": request_id, "printerID": fields["printerId"], "context": context,
            "intent": intent, "qualificationID": self.qualification.qualification_id,
            "identity": {"processID": 123, "processStartedAt": 1_700_000_000, "windowID": 42,
                         "windowFrame": [[0, 30], [1598, 965]], "applicationVersion": "02.08.02.61"},
            "beforeSnapshotID": identifier(), "afterSnapshotID": identifier(),
            "observedAt": datetime.fromtimestamp(self.wall, timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
            "inputAttempts": 2 if command == "home" else 1, "outcome": "requested", "physicalOutcome": "unobserved", "selectedSerialSHA256": self.reports.serial_sha256}
        return {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded", "result": {
            "evidence": "motion_requested", "motionControlConfigured": True, "mutationsEnabled": False, "motion": motion}}

    def assertError(self, code, call):
        with self.assertRaises(MotionError) as caught: call()
        self.assertEqual(caught.exception.code, code)

    def test_default_off_never_calls_worker_or_admits_binding(self):
        adapter = MotionControlAdapter(worker=self.worker, reports=self.reports,
            expected_printer_label="Synthetic H2C", qualification=self.qualification)
        claim, bound = self.claim()
        result = self.execute(claim, bound, adapter)
        self.assertEqual((result.state, result.error, self.worker.calls), ("failed", "motion_control_not_configured", []))

    def test_all_twelve_jog_intents_and_home_use_actual_motion_context_keys(self):
        for axis in "xyz":
            for distance in (-10, -1, 1, 10):
                context = self.reports.context("jog", {"axis": axis, "distance_mm": distance})
                self.assertEqual(set(context), {"printerID", "sessionID", "snapshotID", "observedAt", "selectionGeneration", "hardwareGeneration", "homeFlag", "idle", "upgrading"})
                self.assertEqual(context["homeFlag"], 7)
        self.assertTrue(self.reports.context("home", {"axes": ["x", "y", "z"]})["idle"])

    def test_exact_request_fields_and_durable_gate_before_single_worker_invocation(self):
        claim, bound = self.claim()
        result = self.execute(claim, bound)
        self.assertEqual([call[0] for call in self.worker.calls], ["capabilities", "jog"])
        _, request_id, fields = self.worker.calls[-1]
        self.assertEqual(request_id, claim["job"]["id"])
        self.assertEqual(set(fields), {"printerId", "expectedPrinterLabel", "parameters", "motionContext"})
        self.assertEqual(fields["parameters"], {"axis": "x", "distance_mm": 1})
        self.assertEqual(fields["motionContext"], json.loads(bound.context_json))
        self.assertEqual((result.state, result.input_possible, result.outcome, result.error),
                         ("delivered", True, "requested", None))
        self.assertEqual(result.result["details"]["physicalOutcome"], "unobserved")
        self.assertEqual(self.service.get_job(request_id)["state"], "running")  # Adapter never completes.

    def test_home_unknown_homing_mask_uses_nil_and_requires_two_exact_inputs(self):
        self.reports = self.provider()
        self.receive({"gcode_state": "IDLE", "upgrade_state": {"dis_state": 0}})
        self.adapter = self.make_adapter()
        claim, bound = self.claim("home")
        result = self.execute(claim, bound)
        self.assertIsNone(self.worker.calls[-1][2]["motionContext"]["homeFlag"])
        self.assertEqual((result.state, result.result["details"]["inputAttempts"]), ("delivered", 2))
        validate_service_result(result.result, claim["job"], "delivered")

    def test_full_home_flag_uses_only_axis_bits_and_never_zero_means_homed(self):
        self.receive({"home_flag": 0x100 | 2})
        self.assertError("motion_home_unverified", lambda: self.reports.context("jog", {"axis": "x", "distance_mm": 1}))
        self.assertEqual(self.reports.context("jog", {"axis": "y", "distance_mm": 1})["homeFlag"], 2)
        self.receive({"home_flag": 0x100})
        self.assertError("motion_home_unverified", lambda: self.reports.context("jog", {"axis": "z", "distance_mm": 1}))

    def test_signed32_home_flag_matches_upstream_low_axis_bits_without_zero_fallback(self):
        # Actual H2C representation and signed/unsigned boundaries; no identity
        # or raw report fixture is retained. DevAxis.h reads bits 0/1/2.
        for packed in (-1066969960, -(2**31), -(2**31) + 1, -1, 2**31, 2**32 - 1):
            self.receive({"home_flag": packed})
            mask = packed & 7
            self.assertEqual(self.reports.status()["home_flags"], mask)
            for axis, bit in (("x", 1), ("y", 2), ("z", 4)):
                if mask & bit:
                    self.assertEqual(self.reports.context("jog", {"axis": axis, "distance_mm": 1})["homeFlag"], mask)
                else:
                    self.assertError("motion_home_unverified", lambda: self.reports.context("jog", {"axis": axis, "distance_mm": 1}))
        self.assertEqual(self.worker.calls, [])

    def test_home_flag_outside_signed_or_unsigned_32bit_and_nonintegers_reject(self):
        for invalid in (-(2**31) - 1, 2**32, True, -1.0, "-1"):
            provider = self.provider()
            with self.assertRaisesRegex(MotionError, "motion_report_invalid"):
                provider.receive(json.dumps({"print": {"command": "push_status", "home_flag": invalid}}).encode(), self.receipt())
            with self.assertRaisesRegex(MotionError, "motion_report_disconnected"):
                provider.status()

    def test_unrelated_temperature_packet_does_not_refresh_stale_home_or_idle(self):
        old = self.reports.context("jog", {"axis": "x", "distance_mm": 1})
        self.advance(14)
        self.assertFalse(self.reports.receive(json.dumps({"print": {"command":"push_status","nozzle_temper": 20}}).encode(), self.receipt()))
        self.assertEqual(self.reports.context("jog", {"axis": "x", "distance_mm": 1}), old)
        self.advance(1)
        self.assertError("motion_report_stale", lambda: self.reports.context("jog", {"axis": "x", "distance_mm": 1}))

    def test_partial_report_uses_oldest_required_receipt_not_current_snapshot_time(self):
        initial = self.reports.context("jog", {"axis": "x", "distance_mm": 1})
        self.advance(10)
        self.receive({"gcode_state": "IDLE", "upgrade_state": {"dis_state": 0}})
        latest = self.reports.context("jog", {"axis": "x", "distance_mm": 1})
        self.assertNotEqual(initial["snapshotID"], latest["snapshotID"])
        self.assertEqual(initial["observedAt"], latest["observedAt"])
        self.advance(5)
        self.assertError("motion_report_stale", lambda: self.reports.context("jog", {"axis": "x", "distance_mm": 1}))
        self.assertIsNone(self.reports.context("home", {"axes": ["x", "y", "z"]})["homeFlag"])

    def test_same_receipt_cannot_renew_or_change_evidence(self):
        payload, receipt = self.receive({"home_flag": 7})
        before = self.reports.context("jog", {"axis": "x", "distance_mm": 1})
        self.advance(1)
        self.assertFalse(self.reports.receive(payload, receipt))
        self.assertEqual(before, self.reports.context("jog", {"axis": "x", "distance_mm": 1}))
        self.assertError("motion_report_replayed", lambda: self.reports.receive(payload, replace(receipt, received_uptime=self.now, received_at=self.wall)))
        self.assertError("motion_report_disconnected", lambda: self.reports.context("home", {"axes": ["x", "y", "z"]}))

    def test_wrong_serial_session_and_reordered_receive_are_terminal(self):
        for receipt in (replace(self.receipt(), serial_sha256="b" * 64), replace(self.receipt(), session_id=identifier()),
                        replace(self.receipt(), sequence=0)):
            provider = self.provider()
            self.assertError("motion_report_binding_changed", lambda: provider.receive(b'{"print":{}}', receipt))
        self.receive({"home_flag": 7})
        old = replace(self.receipt(), sequence=1)
        self.assertError("motion_report_reordered", lambda: self.reports.receive(b'{"print":{}}', old))

    def test_malformed_report_does_not_guess_home_idle_or_upgrade(self):
        for payload in (b'{"print":{"command":"push_status","home_flag":true}}', b'{"print":{"command":"push_status","home_flag":7,"home_flag":0}}',
                        b'{"print":{"command":"push_status","upgrade_state":{"dis_state":false}}}', b'{"print":{"command":"push_status","gcode_state":1}}',
                        b'{"print":{"command":"push_status","home_flag":NaN}}'):
            provider = self.provider()
            self.assertError("motion_report_invalid", lambda: provider.receive(payload, self.receipt()))
        provider = self.provider()
        provider.receive(b'{"print":{"command":"push_status","gcode_state":"IDLE","home_flag":7,"upgrade_state":{"status":"UNKNOWN"}}}', self.receipt())
        self.assertError("motion_report_incomplete", lambda: provider.context("jog", {"axis": "x", "distance_mm": 1}))

    def test_busy_upgrading_unknown_and_axis_not_homed_block_before_worker(self):
        cases = ({"gcode_state": "RUNNING"}, {"upgrade_state": {"dis_state": 2}},
                 {"gcode_state": "UNREPORTED"}, {"upgrade_state": {"dis_state": -1}}, {"home_flag": 6})
        for changes in cases:
            provider = self.provider()
            fields = {"gcode_state": "IDLE", "home_flag": 7, "upgrade_state": {"dis_state": 0}, **changes}
            provider.receive(json.dumps({"print": {"command":"push_status", **fields}}).encode(), self.receipt())
            with self.assertRaises(MotionError): provider.context("jog", {"axis": "x", "distance_mm": 1})
        self.assertEqual(self.worker.calls, [])

    def test_received_upgrade_status_invalidates_previous_not_upgrading_evidence(self):
        self.receive({"upgrade_state": {"status": "DOWNLOADING"}})
        self.assertError("motion_report_not_ready", lambda: self.reports.context("jog", {"axis": "x", "distance_mm": 1}))
        self.receive({"upgrade_state": {"status": "UPGRADE_SUCCESS"}})
        self.assertFalse(self.reports.context("jog", {"axis": "x", "distance_mm": 1})["upgrading"])
        self.receive({"upgrade_state": {"status": "UNREPORTED"}})
        self.assertError("motion_report_incomplete", lambda: self.reports.context("jog", {"axis": "x", "distance_mm": 1}))

    def test_clock_rollback_and_future_receipt_do_not_extend_report_freshness(self):
        self.assertError("motion_report_stale", lambda: self.reports.receive(b'{"print":{}}', replace(self.receipt(), received_uptime=self.now + 1)))
        provider = self.provider()
        provider.receive(b'{"print":{"command":"push_status","gcode_state":"IDLE","home_flag":7,"upgrade_state":{"dis_state":0}}}', self.receipt())
        self.wall -= 1
        self.assertError("motion_report_stale", lambda: provider.context("jog", {"axis": "x", "distance_mm": 1}))

    def test_new_actual_reports_can_refresh_same_queued_semantics(self):
        claim, bound = self.claim()
        old_context = json.loads(bound.context_json)
        self.advance(1)
        self.receive({"home_flag": 7, "gcode_state": "IDLE", "upgrade_state": {"dis_state": 0}})
        result = self.execute(claim, bound)
        self.assertEqual(result.outcome, "requested")
        self.assertEqual(self.worker.calls[-1][2]["motionContext"]["snapshotID"], old_context["snapshotID"])

    def test_new_equivalent_reports_do_not_renew_original_motion_review(self):
        claim, bound = self.claim()
        self.advance(15)
        self.receive({"home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}})
        result=self.execute(claim,bound)
        self.assertEqual((result.state,result.error,self.worker.calls),("failed","motion_review_expired",[]))

    def test_motion_review_expiry_during_capability_check_prevents_input(self):
        claim,bound=self.claim()
        def delay():
            self.advance(15)
            self.receive({"home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}})
        self.worker.capability_hook=delay
        result=self.execute(claim,bound)
        self.assertEqual((result.state,result.error),("failed","motion_review_expired"))
        self.assertEqual([call[0] for call in self.worker.calls],["capabilities"])

    def test_changed_target_session_generations_and_job_parameters_block_queue_reuse(self):
        claim, bound = self.claim()
        for changes in ({"session_id": identifier()}, {"selection_generation": 3}, {"hardware_generation": 5},
                        {"verified_serial_sha256": "b" * 64}):
            adapter = self.make_adapter(reports=self.provider(**changes))
            result = self.execute(claim, bound, adapter)
            self.assertEqual((result.state, result.error), ("failed", "motion_queued_binding_changed"))
        altered = {**claim, "job": {**claim["job"], "parameters": {"axis": "z", "distance_mm": 10}}}
        self.assertEqual(self.execute(altered, bound).error, "motion_queued_binding_changed")
        self.assertEqual(self.worker.calls, [])

    def test_context_change_during_capability_check_blocks_physical_command(self):
        self.worker.capability_hook = lambda: self.receive({"gcode_state": "RUNNING"})
        result = self.execute()
        self.assertEqual((result.state, result.input_possible), ("failed", False))
        self.assertEqual([c[0] for c in self.worker.calls], ["capabilities"])

    def test_worker_must_independently_advertise_motion_control_enabled(self):
        self.worker.configured = False
        result = self.execute()
        self.assertEqual((result.state, result.error), ("failed", "motion_worker_not_configured"))
        self.assertEqual([c[0] for c in self.worker.calls], ["capabilities"])

    def test_cancel_before_dispatch_and_after_durable_gate_posts_no_worker_motion(self):
        claim, bound = self.claim()
        self.cancel.set()
        self.assertEqual(self.execute(claim, bound).error, "motion_cancelled")
        self.assertEqual(self.worker.calls, [])
        self.cancel.clear()
        original = self.service.mark_running
        def gate(*args): original(*args); self.cancel.set()
        self.service.mark_running = gate
        result = self.execute(claim, bound)
        self.assertEqual((result.state, result.input_possible), ("failed", False))
        self.assertEqual([c[0] for c in self.worker.calls], ["capabilities"])

    def test_cancel_or_transport_failure_after_dispatch_is_unknown_no_retry(self):
        def cancel(response): self.cancel.set(); return response
        self.worker.action_hook = cancel
        result = self.execute()
        self.assertEqual((result.state, result.input_possible, result.outcome), ("uncertain", True, "unknown"))
        self.assertEqual([c[0] for c in self.worker.calls], ["capabilities", "jog"])

    def test_lost_worker_reply_never_retries_or_invents_receipt(self):
        def fail(_): raise OSError("synthetic lost reply")
        self.worker.action_hook = fail
        result = self.execute()
        self.assertEqual((result.state, result.error, result.result), ("uncertain", "motion_outcome_unknown", None))
        self.assertEqual([c[0] for c in self.worker.calls], ["capabilities", "jog"])

    def test_typed_preinput_rejection_is_failed_but_worker_duplicate_stays_uncertain(self):
        claim, bound = self.claim()
        self.worker.action_hook = lambda response: {"version": 1, "requestId": response["requestId"], "ok": False,
                                                     "state": "failed", "error": "motionHomeStateUnverified"}
        result = self.execute(claim, bound)
        self.assertEqual((result.state, result.input_possible, result.outcome), ("failed", False, "rejected_before_input"))
        # Exercise the actual validator separately; no repeated worker dispatch.
        rejected = {"version": 1, "requestId": bound.job_id, "ok": False, "state": "failed", "error": "motionDuplicateRequest"}
        duplicate = self.adapter._result(rejected, bound, self.worker.calls[-1][2], (self.wall, self.now))
        self.assertEqual((duplicate.state, duplicate.input_possible), ("uncertain", True))

    def test_unknown_home_receipt_preserves_single_open_input_without_confirmation(self):
        def unknown(response):
            response.update(ok=False, state="uncertain")
            motion = response["result"]["motion"]
            motion.update(outcome="unknown", inputAttempts=1)
            del motion["afterSnapshotID"]; del motion["observedAt"]
            return response
        self.worker.action_hook = unknown
        claim, bound = self.claim("home")
        result = self.execute(claim, bound)
        self.assertEqual((result.state, result.outcome, result.result["details"]["inputAttempts"]), ("uncertain", "unknown", 1))

    def test_worker_receipt_binding_intent_and_false_physical_success_rejected(self):
        claim, bound = self.claim()
        result = self.execute(claim, bound)
        fields = self.worker.calls[-1][2]
        original = self.worker_response("jog", bound.job_id, fields)
        for key, value in (("requestID", identifier()), ("printerID", "other"), ("qualificationID", identifier()),
                           ("inputAttempts", True), ("physicalOutcome", "observed"), ("selectedSerialSHA256", "b" * 64)):
            bad = copy(original); bad["result"]["motion"][key] = value
            with self.assertRaises(MotionError): self.adapter._result(bad, bound, fields, (self.wall, self.now))
        bad = copy(original); bad["result"]["motion"]["context"]["hardwareGeneration"] = 99
        self.assertError("motion_worker_context_changed", lambda: self.adapter._result(bad, bound, fields, (self.wall, self.now)))
        bad = copy(original); bad["result"]["motion"]["intent"]["distanceMM"] = 10
        self.assertError("motion_worker_intent_changed", lambda: self.adapter._result(bad, bound, fields, (self.wall, self.now)))
        self.assertEqual(result.state, "delivered")

    def test_wrong_app_geometry_reused_snapshot_and_stale_result_are_rejected(self):
        claim, bound = self.claim()
        self.execute(claim, bound)
        fields = self.worker.calls[-1][2]
        original = self.worker_response("jog", bound.job_id, fields)
        for key, value in (("processID", True), ("applicationVersion", "wrong-build"), ("windowFrame", [[0, 0], [800, 600]])):
            bad = copy(original); bad["result"]["motion"]["identity"][key] = value
            with self.assertRaises(MotionError): self.adapter._result(bad, bound, fields, (self.wall, self.now))
        bad = copy(original); bad["result"]["motion"]["afterSnapshotID"] = bad["result"]["motion"]["beforeSnapshotID"]
        with self.assertRaises(MotionError): self.adapter._result(bad, bound, fields, (self.wall, self.now))
        bad = copy(original); bad["result"]["motion"]["observedAt"] = "2020-01-01T00:00:00Z"
        self.assertError("motion_worker_result_stale", lambda: self.adapter._result(bad, bound, fields, (self.wall, self.now)))

    def test_service_validator_denies_success_and_cross_job_or_other_action_receipts(self):
        claim, bound = self.claim()
        result = self.execute(claim, bound)
        validate_service_result(result.result, claim["job"], "delivered")
        for state in ("succeeded", "failed", "uncertain"):
            with self.assertRaises(MotionError): validate_service_result(result.result, claim["job"], state)
        for changed in ({"id": identifier()}, {"printer_id": "other"}, {"kind": "set_chamber_light"},
                        {"parameters": {"axis": "x", "distance_mm": 10}}):
            with self.assertRaises(MotionError): validate_service_result(result.result, {**claim["job"], **changed}, "delivered")

    def test_actual_service_records_delivery_without_claiming_movement(self):
        claim, bound = self.claim()
        result = self.execute(claim, bound)
        with self.assertRaises(ControllerError):
            self.service.complete(bound.job_id, claim["claim_token"], "succeeded", result.result)
        self.assertEqual(self.service.get_job(bound.job_id)["state"], "running")
        self.service.complete(bound.job_id, claim["claim_token"], result.state, result.result, result.error)
        retained = self.service.get_job(bound.job_id)
        self.assertEqual(retained["state"], "delivered")
        self.assertEqual(retained["result"]["details"]["physicalOutcome"], "unobserved")
        second, _ = self.claim()
        self.assertNotEqual(second["job"]["id"], bound.job_id)

    def test_existing_ledger_rejects_same_request_through_new_adapter(self):
        claim, bound = self.claim()
        self.execute(claim, bound)
        before = len(self.worker.calls)
        replay = self.execute(claim, bound, self.make_adapter())
        self.assertEqual((replay.state, replay.error, len(self.worker.calls)), ("failed", "motion_job_not_claimed", before))

    def test_restart_preserves_possible_input_and_fences_another_physical_job(self):
        claim, bound = self.claim()
        self.execute(claim, bound)
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, clock=lambda: self.now, wall=lambda: self.wall)
        self.attach_synthetic_identity()
        self.assertEqual(self.service.get_job(bound.job_id)["state"], "uncertain")
        self.assertEqual(self.execute(claim, bound).error, "motion_queued_binding_changed")
        self.service.worker_update("synthetic-worker", {"jog": True, "home": True}, {
            "id": "synthetic-printer", "name": "Synthetic H2C", "state": "idle", "observed_at": utc(self.wall), "cloud_connected": True,
            "identity": {"schema_version": 1, "serial_sha256": "a" * 64, "source": "connect_selected_device_ui"}})
        with self.assertRaises(ControllerError) as caught: self.claim()
        self.assertEqual(caught.exception.code, "printer_action_unresolved")

    def test_actual_workerprocess_builder_sends_exact_contract_to_synthetic_executable(self):
        # Real WorkerProcess serializer/argv/correlation; fake Python executable,
        # fake .app directory and synthetic private configuration only.
        self.reports = self.provider(verified_serial_sha256=hashlib.sha256(b"SYNTHETIC12345").hexdigest())
        self.receive({"home_flag": 7, "gcode_state": "IDLE", "upgrade_state": {"dis_state": 0}})
        self.adapter = self.make_adapter()
        app = self.root / "Synthetic.app"; app.mkdir()
        qualifier = self.root / "synthetic-qualification.json"; qualifier.write_text("{}"); qualifier.chmod(0o600)
        worker_state = self.root / "worker-state"; worker_state.mkdir(mode=0o700)
        recorded = self.root / "request.json"
        helper = self.root / "synthetic-worker"
        helper.write_text("#!/usr/bin/python3\nimport json,sys,uuid\n"
            "r=json.loads(sys.stdin.readline())\n"
            "p={'motionControlConfigured':True,'supportedCommands':['jog','home'],'mutationsEnabled':False}\n"
            "if r['command']!='capabilities':\n"
            " with open(" + repr(str(recorded)) + ",'w') as f: json.dump({'request':r,'argv':sys.argv[1:]},f)\n"
            " c=r['motionContext']; i={'command':r['command'],'axis':r['parameters']['axis'],'distanceMM':int(r['parameters']['distance_mm'])}\n"
            " m={'schemaVersion':1,'requestID':r['requestId'],'printerID':r['printerId'],'context':c,'intent':i,'qualificationID':" + repr(self.qualification.qualification_id) + ",\n"
            "    'identity':{'processID':123,'processStartedAt':1700000000,'windowID':42,'windowFrame':[[0,30],[1598,965]],'applicationVersion':'02.08.02.61'},\n"
            "    'beforeSnapshotID':str(uuid.uuid4()),'afterSnapshotID':str(uuid.uuid4()),'observedAt':c['observedAt'],'inputAttempts':1,'outcome':'requested','physicalOutcome':'unobserved','selectedSerialSHA256':'0965cbc5c7ede37eec877bc05f68abad7fc7f40277153b0690d285787bd78ad9'}\n"
            " p={'motionControlConfigured':True,'mutationsEnabled':False,'evidence':'motion_requested','motion':m}\n"
            "print(json.dumps({'version':1,'requestId':r['requestId'],'ok':True,'state':'succeeded','result':p}))\n")
        helper.chmod(0o700)
        worker = WorkerProcess(helper, app, hashlib.sha256(helper.read_bytes()).hexdigest(), motion_control=True,
                               motion_qualification_path=qualifier, motion_state_root=worker_state,
                               motion_qualification_sha256=hashlib.sha256(qualifier.read_bytes()).hexdigest(),
                               motion_printer_serial="SYNTHETIC12345")
        self.assertTrue(worker.prewarm_motion_capabilities())
        claim, bound = self.claim()
        result = self.execute(claim, bound, self.make_adapter(worker=worker))
        self.assertEqual((result.state, result.outcome), ("delivered", "requested"))
        sent = json.loads(recorded.read_text())
        self.assertEqual(set(sent["request"]), {"version", "requestId", "command", "printerId", "expectedPrinterLabel", "parameters", "motionContext"})
        self.assertEqual(sent["request"]["requestId"], bound.job_id)
        self.assertEqual(sent["argv"], ["--application-path", str(app), "--motion-control", "true",
            "--motion-qualification-path", str(qualifier), "--motion-state-root", str(worker_state),
            "--motion-qualification-sha256", hashlib.sha256(qualifier.read_bytes()).hexdigest(),
            "--motion-printer-serial", "SYNTHETIC12345"])


if __name__ == "__main__": unittest.main()
