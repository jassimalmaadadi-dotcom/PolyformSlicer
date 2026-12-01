"""Real durable stopped-Print resolution plus Connect-primary/Studio-motion wiring.

All reports, applications and inputs are synthetic; no live worker is launched.
"""
import json
import threading
import unittest
import uuid

from controller.server.motion_control import MotionQualificationBinding
from controller.server.motion_runtime import MotionRuntime
from controller.server.service import ControllerError, timestamp, utc
from controller.server.supervisor import WorkerSupervisor
from controller.server.task_observation import TaskStreamReceipt
from controller.server.tests.test_connect_preparation import SYNTHETIC_SERIAL
from controller.server.tests import test_print_tracking


def uid(): return str(uuid.uuid4())


class MotionPrintResolutionTests(unittest.TestCase):
    def setUp(self):
        # Reuse the real guarded-dispatch fixture and validated acknowledgement,
        # not a fabricated resolution dictionary or a mocked additions().
        self.history = test_print_tracking.PrintTrackingTests(methodName="runTest")
        self.history.setUp()
        self.addCleanup(self.history.doCleanups)
        self.service, self.clock = self.history.service, self.history.clock
        self.serial = self.history.d["serial_sha256"]
        self.sequence = 0
        self.calls = []

    def acknowledge(self):
        self.history.pair("failed")
        return self.service.print_tracking.acknowledge(self.history.job["id"],
            json.dumps(self.history.ack()).encode())["job"]["print_resolution"]

    def configure_motion(self, home_flags=0):
        case = self
        class ConnectPrimary:
            adapter = "connect"
            def request(self, *args, **kwargs):
                raise AssertionError("Motion may not enter the Connect primary")
        class MotionWorker:
            adapter = "studio"
            motion_control = True
            def request(self, command, *, request_id=None, fields=None, cancel=None):
                case.assertTrue(case.supervisor.operation_lock._is_owned())
                case.calls.append((command, request_id))
                if command == "capabilities":
                    return {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded",
                        "result": {"motionControlConfigured": True, "mutationsEnabled": False,
                                   "supportedCommands": ["home", "jog"]}}
                case.assertEqual(case.service.get_job(request_id)["state"], "running")
                intent = {"command": command}
                if command == "jog": intent.update(axis="x", distanceMM=1)
                motion = {"schemaVersion": 1, "requestID": request_id, "printerID": fields["printerId"],
                    "context": fields["motionContext"], "intent": intent, "qualificationID": case.qualification.qualification_id,
                    "selectedSerialSHA256": case.serial,
                    "identity": {"processID": 123, "processStartedAt": 1_700_000_000, "windowID": 42,
                        "windowFrame": [[0, 30], [1598, 965]], "applicationVersion": "02.08.02.61"},
                    "beforeSnapshotID": uid(), "afterSnapshotID": uid(), "observedAt": utc(case.clock.wall_time),
                    "inputAttempts": 2 if command == "home" else 1, "outcome": "requested", "physicalOutcome": "unobserved"}
                return {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded", "result": {
                    "evidence": "motion_requested", "motionControlConfigured": True, "mutationsEnabled": False, "motion": motion}}
        self.supervisor = WorkerSupervisor(self.service, ConnectPrimary(), adapter="connect",
            printer_id=self.history.job["printer_id"], printer_label="Synthetic H2C", expected_printer_serial=SYNTHETIC_SERIAL,
            qualified_commands=("refresh_status", "prepare_print"), enrolled_app_instance_id=self.history.app_id,
            review_observation_qualified=True, supervised_dispatch_authorize=True, paired_print_confirmation=True,
            cancel=threading.Event())
        self.history.supervisor = self.supervisor
        self.history.worker_status()  # Primary advertises no home/jog, Cloud unknown.
        self.qualification = MotionQualificationBinding(uid(), "02.08.02.61", 1598, 965, frozenset({"home", "xPlus1"}))
        self.runtime = MotionRuntime(printer_id=self.history.job["printer_id"], verified_serial_sha256=self.serial,
            expected_printer_label="Synthetic H2C", selection_generation=0, hardware_generation=0,
            worker=MotionWorker(), qualification=self.qualification, enabled=True,
            wall=lambda: self.clock.wall_time, monotonic=lambda: self.clock.monotonic)
        self.service.motion_controls = self.runtime
        self.session = uid(); self.sink = self.runtime.sink_factory(self.session, self.serial)
        self.receive(home_flags)

    def receive(self, home_flags=0):
        self.sequence += 1
        self.sink.receive(json.dumps({"print": {"command": "push_status", "home_flag": home_flags,
            "gcode_state": "IDLE", "upgrade_state": {"dis_state": 0}}}).encode(),
            TaskStreamReceipt(self.session, self.serial, self.sequence, self.clock.wall_time, self.clock.monotonic))

    def raw(self, kind="home"):
        motion = self.service.status()["motion_control"]
        return json.dumps({"id": uid(), "controller_id": self.service.controller_id, "session_id": self.service.session_id,
            "kind": kind, "printer_id": self.history.job["printer_id"],
            "parameters": {"axes": ["x", "y", "z"]} if kind == "home" else {"axis": "x", "distance_mm": 1},
            "motion_review": {k: motion[k] for k in ("schema_version", "provider_id", "adapter_session_id",
                "selection_generation", "hardware_generation", "snapshot_id")}}).encode()

    def assert_blocked(self, raw=None):
        status = self.service.status()
        self.assertFalse(status["capabilities"]["home"])
        with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
            self.service.submit(raw or self.raw())
        self.assertEqual(self.calls, [])
        self.history.unchanged()

    def test_acknowledged_print_admits_only_new_reviewed_home_and_jog_via_connect_primary(self):
        receipt = self.acknowledge(); self.clock.tick(2); self.configure_motion()
        status = self.service.status()
        self.assertTrue(status["capabilities"]["paired_print_confirmation"])
        self.assertFalse(self.service.worker["capabilities"].get("home", False))
        self.assertFalse(self.service.worker["capabilities"].get("jog", False))
        self.assertIsNone(status["printer"]["cloud_connected"])
        self.assertTrue(status["capabilities"]["home"]); self.assertFalse(status["capabilities"]["jog"])
        raw = self.raw(); home, _ = self.service.submit(raw)
        self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        self.assertEqual(self.service.submit(raw), (self.service.get_job(home["id"]), False))
        self.assertIsNone(self.supervisor.run_next())
        self.clock.tick(2); self.history.worker_status(); self.receive(7)
        self.assertTrue(self.service.status()["capabilities"]["jog"])
        self.service.submit(self.raw("jog")); self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        self.assertEqual([c for c, _ in self.calls if c != "capabilities"], ["home", "jog"])
        self.assertEqual(self.service.get_job(self.history.job["id"])["print_resolution"], receipt)
        self.history.unchanged()
        # Generic Print admission is unchanged, even for acknowledged history.
        self.service.worker["capabilities"]["print"] = True
        self.service.worker["printer"].update(state="idle", cloud_connected=True)
        with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
            self.service._ready("print", self.history.job["printer_id"])

    def test_unacknowledged_failed_card_still_fences_motion(self):
        self.history.pair("failed"); self.clock.tick(2); self.configure_motion()
        self.assertTrue(self.service.status()["motion_control"]["actions"]["home"])
        self.assert_blocked()

    def test_validated_terminal_after_observed_start_allows_later_home(self):
        self.history.pair("printing"); self.history.pair("finished")
        self.assertEqual(self.service.get_job(self.history.job["id"])["print_resolution"]["kind"],
                         "connect_terminal_after_start")
        self.clock.tick(2); self.configure_motion()
        self.assertTrue(self.service.status()["capabilities"]["home"])
        self.service.submit(self.raw()); self.assertEqual(self.supervisor.run_next()["state"], "delivered")
        self.history.unchanged()

    def test_nonterminal_task_event_cannot_be_used_as_a_stop_resolution(self):
        self.history.pair("printing")
        receipt = self.service.get_job(self.history.job["id"])["print_observation"]
        self.service.db.execute("INSERT INTO print_resolutions VALUES(?,?,?,?,?)",
            (self.history.job["id"], receipt["receipt_id"], "synthetic-corrupt-index", self.clock.wall_time, json.dumps(receipt)))
        self.clock.tick(2); self.configure_motion()
        self.assert_blocked()

    def test_corrupt_wrong_serial_or_false_acknowledgement_still_fences_motion(self):
        receipt = self.acknowledge(); self.clock.tick(2); self.configure_motion()
        for change in ("malformed", "serial", "confirmation"):
            with self.subTest(change=change):
                value = json.loads(json.dumps(receipt))
                if change == "serial":
                    value["first"]["serial_sha256"] = value["last"]["serial_sha256"] = "f" * 64
                elif change == "confirmation": value["previous_job_stopped"] = False
                body = "{bad" if change == "malformed" else json.dumps(value)
                self.service.db.execute("UPDATE print_resolutions SET body=?", (body,))
                self.assert_blocked()

    def test_original_review_before_resolution_cannot_be_refreshed_into_permission(self):
        self.history.pair("failed"); self.configure_motion(); old = self.raw()
        self.clock.tick(1); self.history.observe(self.history.sample("failed"))
        self.service.print_tracking.acknowledge(self.history.job["id"], json.dumps(self.history.ack()).encode())
        self.clock.tick(2); self.history.worker_status(); self.receive()
        self.assertTrue(self.service.status()["capabilities"]["home"])
        with self.assertRaisesRegex(ControllerError, "printer_action_unresolved"):
            self.service.submit(old)
        self.assertEqual(self.calls, []); self.history.unchanged()

    def test_report_not_after_resolution_and_other_uncertain_operations_remain_blocked(self):
        self.acknowledge(); self.configure_motion()  # Same receipt time is insufficient.
        self.assert_blocked()
        self.clock.tick(2); self.receive()
        row = dict(self.history.original)
        for kind in ("home", "jog", "ams_dry_start"):
            with self.subTest(kind=kind):
                row.update(id=uid(), kind=kind)
                self.service.db.execute("INSERT INTO jobs VALUES(" + ",".join("?" * len(row)) + ")", tuple(row.values()))
                self.assert_blocked()
                self.service.db.execute("DELETE FROM jobs WHERE id=?", (row["id"],))

    def test_valid_resolution_for_old_serial_does_not_admit_new_selected_serial(self):
        receipt = self.acknowledge(); self.clock.tick(2)
        self.serial = "b" * 64
        self.history.d = {**self.history.d, "serial_sha256": self.serial}
        self.configure_motion()
        self.assertEqual(self.service.get_job(self.history.job["id"])["print_resolution"], receipt)
        self.assertTrue(self.service.status()["motion_control"]["actions"]["home"])
        self.assert_blocked()

    def test_old_queued_creation_or_original_report_is_not_revived_at_claim(self):
        receipt = self.acknowledge(); self.clock.tick(2); self.configure_motion()
        resolved = timestamp(receipt["recorded_at"])
        for changed in ("created", "context"):
            with self.subTest(changed=changed):
                job, _ = self.service.submit(self.raw())
                if changed == "created":
                    self.service.db.execute("UPDATE jobs SET created=? WHERE id=?", (resolved, job["id"]))
                else:
                    held = self.service.db.execute("SELECT context FROM job_motion_bindings WHERE job=?", (job["id"],)).fetchone()
                    context = json.loads(held["context"]); context["observedAt"] = receipt["recorded_at"]
                    self.service.db.execute("UPDATE job_motion_bindings SET context=? WHERE job=?",
                        (json.dumps(context, sort_keys=True, separators=(",", ":")).encode(), job["id"]))
                self.assertIsNone(self.supervisor.run_next())
                self.assertEqual(self.service.get_job(job["id"])["state"], "accepted")
                self.assertEqual(self.calls, [])
                self.history.unchanged()
                self.clock.tick(16)
                self.assertEqual(self.service.get_job(job["id"])["error"]["code"], "queue_expired")
                self.history.worker_status(); self.receive()
