"""Fail closed on print success until target-bound acceptance is qualified."""
import unittest

from controller.server.service import ControllerService, KINDS, utc
from controller.server.supervisor import WorkerSupervisor
import test_controller


class SuccessfulPrintWorker:
    """A synthetic possible dispatch returning an unqualified success enum."""
    def __init__(self, fixture, evidence):
        self.fixture, self.evidence = fixture, evidence
        self.calls = []

    def request(self, command, **arguments):
        self.calls.append((command, arguments))
        if command == "capabilities":
            return {"ok": True, "result": {"mutationsEnabled": True, "supportedCommands": ["print"]}}
        self.fixture.assertEqual(command, "print")
        self.fixture.assertEqual(self.fixture.service.get_job(arguments["request_id"])["state"], "running")
        return {"ok": True, "state": "succeeded", "result": {"evidence": self.evidence}}


class PrintAcceptanceTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.artifact, _ = self.upload()

    def intent(self, printer="synthetic-printer"):
        return self.body("print", printer_id=printer, artifact_id=self.artifact["artifact_id"],
                         parameters={"plate_index": 1, "artifact_sha256": self.artifact["sha256"],
                                     "artifact_byte_count": self.artifact["byte_count"]})

    def reject_success(self, evidence, details=None):
        printer = "synthetic-" + evidence
        self.ready(id=printer)
        job, _ = self.service.submit(self.intent(printer))
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        result = {"evidence": evidence}
        if details is not None:
            result["details"] = details
        self.assertCode("print_acceptance_unqualified", lambda: self.service.complete(
            job["id"], claim["claim_token"], "succeeded", result))
        self.assertEqual(self.service.get_job(job["id"])["state"], "running")
        self.service.complete(job["id"], claim["claim_token"], "uncertain", error="print_acceptance_unqualified")

    def test_service_rejects_each_bare_print_success_enum(self):
        for evidence in ("printer_acceptance_confirmed", "printer_execution_observed"):
            with self.subTest(evidence=evidence):
                self.reject_success(evidence)

    def test_service_rejects_unbound_details_as_print_qualification(self):
        for evidence in ("printer_acceptance_confirmed", "printer_execution_observed"):
            with self.subTest(evidence=evidence):
                self.reject_success(evidence, {"vendor_job_id": "synthetic-task", "send_performed": True})

    def ready_for(self, supervisor):
        self.identity_monitor.report()
        self.service.worker_update(supervisor.worker_id, {kind: True for kind in KINDS},
            {"id": "synthetic-printer", "name": "Offline test fixture", "state": "idle",
             "observed_at": utc(self.clock.wall_time), "cloud_connected": True,
             "identity": {"schema_version": 1, "serial_sha256": self.identity_monitor.serial, "source": "connect_selected_device_ui"}})

    def assert_uncertain_once(self, evidence):
        worker = SuccessfulPrintWorker(self, evidence)
        supervisor = WorkerSupervisor(self.service, worker, printer_id="synthetic-printer",
                                      printer_label="Offline test fixture", qualified_commands=("print",))
        self.ready_for(supervisor)
        raw = self.intent()
        first, _ = self.service.submit(raw)
        self.clock.tick(1)
        queued, _ = self.service.submit(self.intent())
        completed = supervisor.run_next()
        self.assertEqual(completed["id"], first["id"])
        self.assertEqual(completed["state"], "uncertain")
        self.assertEqual(completed["error"]["code"], "print_acceptance_unqualified")
        self.assertIsNone(completed["result"])
        self.assertEqual(self.service.get_job(queued["id"])["state"], "accepted")
        repeated, created = self.service.submit(raw)
        self.assertFalse(created)
        self.assertEqual(repeated["state"], "uncertain")
        self.assertCode("printer_action_unresolved", lambda: self.service.submit(self.intent()))
        self.assertIsNone(supervisor.run_next())
        self.assertEqual([call[1]["request_id"] for call in worker.calls if call[0] == "print"], [first["id"]])

        # A fresh synthetic idle report after restart must not reopen dispatch.
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id,
                                         clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)
        supervisor.service = self.service
        self.ready_for(supervisor)
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")
        # No intact guarded no-dispatch binding exists for this generic Print.
        self.assertEqual(self.service.get_job(queued["id"])["state"], "uncertain")
        self.assertCode("printer_action_unresolved", lambda: self.service.submit(self.intent()))
        self.assertIsNone(supervisor.run_next())
        self.assertEqual([call[1]["request_id"] for call in worker.calls if call[0] == "print"], [first["id"]])

    def test_supervisor_acceptance_enum_is_uncertain_and_never_replayed(self):
        self.assert_uncertain_once("printer_acceptance_confirmed")

    def test_supervisor_execution_enum_is_uncertain_and_never_replayed(self):
        self.assert_uncertain_once("printer_execution_observed")

    def test_supervisor_other_success_enum_cannot_bypass_print_gate(self):
        self.assert_uncertain_once("status_observed")


if __name__ == "__main__":
    unittest.main()
