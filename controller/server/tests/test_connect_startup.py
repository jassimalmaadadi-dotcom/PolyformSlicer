"""Synthetic startup navigation admission; no subprocess, AX or printer IO."""
import copy
import hashlib
from pathlib import Path
import tempfile
import threading
import unittest
import uuid

from controller.server.service import ControllerService, KINDS, utc
from controller.server.supervisor import CONNECT_ID, CONNECT_VERSION, WorkerSupervisor

SERIAL = "SYNTHETIC12345"


class StartupWorker:
    def __init__(self, clock):
        self.clock = clock
        self.calls = []
        self.fail = False
        self.changes = {}
        self.after_capabilities = lambda: None

    def request(self, command, **arguments):
        self.calls.append((command, arguments))
        request_id = str(uuid.uuid4())
        base = {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded"}
        if command == "capabilities":
            self.after_capabilities()
            return {**base, "result": {"uiPreparationConfigured": True, "mutationsEnabled": True,
                "supportedCommands": ["stagePackage", "inspectStage", "inspectConnectAbout", "initializeConnectAbout"]}}
        if self.fail:
            return {**base, "ok": False, "state": "failed", "error": "connectInspectionUnqualified"}
        report = {"adapter": {"id": CONNECT_ID, "version": CONNECT_VERSION}, "processID": 1234,
            "processStartedAt": self.clock - 100, "observedAt": utc(self.clock),
            "evidence": "connect_device_identity_observed", "targetIdentityVerified": True,
            "physicalCapabilities": False, "artifactVerified": False, "mappingQualified": False,
            "printerCommandsExecuted": 0, "deviceIdentity": {"model": "H2C",
                "serialSHA256": hashlib.sha256(SERIAL.encode()).hexdigest(), "firmware": "01.02.03.04",
                "accessoryModels": [], "accessoryFirmware": []}}
        return {**base, "result": {**report, **self.changes}}


class ConnectStartupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.now = 1800000000
        self.root = Path(self.temp.name) / "state"
        self.controller_id = str(uuid.uuid4())
        self.service = ControllerService(self.root, self.controller_id, wall=lambda: self.now)
        self.addCleanup(lambda: self.service.close())
        self.worker = StartupWorker(self.now)
        self.cancel = threading.Event()
        self.supervisor = WorkerSupervisor(self.service, self.worker, printer_id="synthetic-printer",
            printer_label="Synthetic H2C", qualified_commands=("refresh_status", "prepare_print"),
            adapter="connect", expected_printer_serial=SERIAL, cancel=self.cancel)

    def unresolved(self, state="uncertain"):
        job_id = str(uuid.uuid4())
        self.service.db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
            (job_id, "0" * 64, "print", "synthetic-printer", "{}", None, state,
             self.now, self.now + 120, self.now, None, "synthetic_unresolved"))
        return job_id

    def test_initialization_publishes_identity_before_initial_status(self):
        result = self.supervisor.initialize_connect_session()
        self.assertEqual(result["state"], "ready")
        self.assertEqual([c for c, _ in self.worker.calls], ["capabilities", "initializeConnectAbout"])
        self.assertEqual(self.worker.calls[-1][1]["fields"], {"expectedPrinterSerial": SERIAL, "expectedPrinterLabel": "Synthetic H2C"})
        status = self.service.status()
        self.assertEqual(status["printer"]["id"], "synthetic-printer")
        self.assertEqual(status["printer"]["state"], "unknown")
        self.assertIsNone(status["printer"]["cloud_connected"])
        self.assertTrue(status["capabilities"]["prepare_print"])
        self.assertFalse(status["capabilities"]["print"])
        self.assertFalse(status["capabilities"]["supervised_dispatch_authorize"])

    def test_only_one_startup_invocation_and_refresh_is_read_only(self):
        first = self.supervisor.initialize_connect_session()
        self.assertEqual(self.supervisor.initialize_connect_session(), first)
        self.supervisor.refresh()
        self.supervisor.refresh()
        names = [c for c, _ in self.worker.calls]
        self.assertEqual(names.count("initializeConnectAbout"), 1)
        self.assertEqual(names.count("inspectConnectAbout"), 2)

    def test_unknown_scene_keeps_connection_health_and_job_reads_available(self):
        job_id = self.unresolved(state="failed")
        self.worker.fail = True
        result = self.supervisor.initialize_connect_session()
        self.assertEqual(result, {"state": "manual_state_required", "reason": "connect_startup_state_required"})
        self.assertTrue(self.service.health()["ok"])
        self.assertIsNone(self.service.status()["printer"])
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertEqual(self.service.get_job(job_id)["id"], job_id)
        self.assertEqual(self.supervisor.initialize_connect_session(), result)
        self.assertEqual([c for c, _ in self.worker.calls].count("initializeConnectAbout"), 1)

    def test_unresolved_physical_start_prevents_all_helper_navigation(self):
        job_id = self.unresolved()
        result = self.supervisor.initialize_connect_session()
        self.assertEqual(result["reason"], "printer_action_unresolved")
        self.assertEqual(self.worker.calls, [])
        self.assertEqual(self.service.get_job(job_id)["state"], "uncertain")
        self.assertIsNone(self.service.status()["printer"])

    def test_restart_retains_uncertainty_fence_and_existing_job(self):
        job_id = self.unresolved(state="running")
        self.service.close()
        self.service = ControllerService(self.root, self.controller_id, wall=lambda: self.now)
        self.supervisor.service = self.service
        self.assertEqual(self.supervisor.initialize_connect_session()["reason"], "printer_action_unresolved")
        self.assertEqual(self.worker.calls, [])
        self.assertEqual(self.service.get_job(job_id)["state"], "uncertain")

    def test_changed_ledger_after_capabilities_prevents_navigation(self):
        self.worker.after_capabilities = self.unresolved
        self.assertEqual(self.supervisor.initialize_connect_session()["reason"], "printer_action_unresolved")
        self.assertEqual([c for c, _ in self.worker.calls], ["capabilities"])

    def test_cancellation_before_navigation_never_relaunches(self):
        self.worker.after_capabilities = self.cancel.set
        self.assertEqual(self.supervisor.initialize_connect_session()["state"], "manual_state_required")
        self.assertEqual([c for c, _ in self.worker.calls], ["capabilities"])
        self.cancel.clear()
        self.supervisor.initialize_connect_session()
        self.assertEqual([c for c, _ in self.worker.calls], ["capabilities"])

    def test_wrong_identity_or_physical_claim_never_publishes(self):
        for change in ({"physicalCapabilities": True}, {"printerCommandsExecuted": 1},
                       {"deviceIdentity": {"model": "H2C", "serialSHA256": "0" * 64,
                          "firmware": "01.02.03.04", "accessoryModels": [], "accessoryFirmware": []}}):
            with self.subTest(change=change):
                self.worker.changes = copy.deepcopy(change)
                self.supervisor.connect_initialization_attempted = False
                self.assertEqual(self.supervisor.initialize_connect_session()["state"], "manual_state_required")
                self.assertIsNone(self.service.status()["printer"])


if __name__ == "__main__":
    unittest.main()
