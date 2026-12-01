"""Synthetic Connect configuration, identity and import/reconciliation only."""
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock
import uuid

from controller.server.service import ControllerService, KINDS, utc
from controller.server.supervised_server import load_worker_config
from controller.server.supervisor import CONNECT_ID, CONNECT_VERSION, SupervisorError, WorkerProcess, WorkerSupervisor
import test_controller
import test_supervisor

SYNTHETIC_SERIAL = "SYNTHETIC12345"


class ConnectWorker:
    def __init__(self, fixture):
        self.fixture = fixture
        self.calls, self.attempts = [], {}
        self.identity_changes, self.stage_changes = {}, {}
        self.stage_top_changes = {}
        self.initial_success = False

    def metadata(self):
        return {"adapter": {"id": CONNECT_ID, "version": CONNECT_VERSION}, "processID": 12345,
                "processStartedAt": self.fixture.clock.wall_time - 100,
                "observedAt": utc(self.fixture.clock.wall_time)}

    def request(self, command, **arguments):
        self.calls.append((command, arguments))
        request_id = arguments.get("request_id", str(uuid.uuid4()))
        response = {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded"}
        if command == "capabilities":
            return {**response, "result": {"mutationsEnabled": True, "uiPreparationConfigured": True,
                                           "supportedCommands": ["inspectConnectAbout", "stagePackage", "inspectStage", "print"]}}
        self.fixture.assertEqual(arguments["fields"]["expectedPrinterSerial"], SYNTHETIC_SERIAL)
        if command == "inspectConnectAbout":
            self.fixture.assertEqual(arguments["fields"], {"expectedPrinterSerial": SYNTHETIC_SERIAL, "saveScreenshot": False})
            payload = {**self.metadata(), "evidence": "connect_device_identity_observed", "targetIdentityVerified": True,
                       "physicalCapabilities": False, "artifactVerified": False, "mappingQualified": False, "printerCommandsExecuted": 0,
                       "deviceIdentity": {"model": "H2C", "serialSHA256": hashlib.sha256(SYNTHETIC_SERIAL.encode()).hexdigest(),
                                          "firmware": "01.02.03.04", "accessoryModels": ["AMS 2 Pro (1)"], "accessoryFirmware": ["01.02.03.04"]}}
            return {**response, "result": {**payload, **self.identity_changes}}
        job = self.fixture.service.get_job(request_id)
        if command == "stagePackage":
            self.fixture.assertEqual(job["state"], "running")
            self.fixture.assertEqual(set(arguments["fields"]), {"artifactPath", "parameters", "expectedPrinterSerial"})
            metadata = self.metadata()
            self.attempts[request_id] = {"parameters": copy.deepcopy(arguments["fields"]["parameters"]),
                                         "process": [metadata["processID"], metadata["processStartedAt"]]}
            if not self.initial_success:
                return {**response, "ok": False, "state": "uncertain", "result": {"evidence": "open_request_delivered"}}
        else:
            self.fixture.assertEqual(command, "inspectStage")
            self.fixture.assertEqual(set(arguments["fields"]), {"parameters", "expectedPrinterSerial"})
        metadata = self.metadata()
        attempt = self.attempts.get(request_id)
        bound = (isinstance(attempt, dict) and attempt.get("parameters") == arguments["fields"]["parameters"] and
                 attempt.get("process") == [metadata["processID"], metadata["processStartedAt"]])
        stage = {"artifactID": job["artifact_id"], "artifactSHA256": job["parameters"]["artifact_sha256"],
                 "artifactBytes": job["parameters"]["artifact_byte_count"], "stagedFilename": "stage-" + request_id + ".gcode.3mf",
                 "candidateBasis": "connectImportAttemptAndUniqueFilenameSummary", "stagedFileVerified": True,
                 "uniqueImportedFilenameVerified": True, "instanceBindingVerified": bound,
                 "packageSummaryVerified": True, "openRequestDelivered": False, "sendImplemented": False,
                 "previewVerified": False, "reviewPresented": False, "acceptanceConfirmed": False, **self.stage_changes}
        return {**response, "result": {**self.metadata(), "evidence": "package_opened", "mutationsEnabled": False,
                "physicalCapabilities": False, "mappingQualified": False, "artifactVerified": True, "packageStage": stage, **self.stage_top_changes}}


class ConnectPreparationTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.worker = ConnectWorker(self)
        self.supervisor = self.make_supervisor()

    def make_supervisor(self, prepare=True):
        return WorkerSupervisor(self.service, self.worker, printer_id="synthetic-printer", printer_label="Synthetic H2C",
                                qualified_commands=("refresh_status", "prepare_print") if prepare else ("refresh_status",),
                                adapter="connect", expected_printer_serial=SYNTHETIC_SERIAL)

    def prepare(self):
        self.supervisor.refresh()
        artifact, _ = self.upload()
        raw = self.body("prepare_print", artifact_id=artifact["artifact_id"], parameters={"plate_index": 1,
                        "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]})
        job, _ = self.service.submit(raw)
        result = self.supervisor.run_next()
        self.assertEqual(result["state"], "uncertain")
        self.assertIsNone(result["result"])
        return job

    def inspect(self, job):
        self.service.request_reconciliation(job["id"], json.dumps({"controller_id": self.controller_id,
                "session_id": self.service.session_id, "printer_id": job["printer_id"]}).encode())
        return self.supervisor.reconcile_next()

    def test_retained_device_route_restoration_requires_independent_inspection_and_never_reimports(self):
        job = self.prepare(); original = self.worker.request; calls = []; restored = False
        def request(command, **arguments):
            nonlocal restored
            calls.append(command)
            if command == "capabilities":
                reply = original(command, **arguments)
                reply["result"]["supportedCommands"].append("restoreConnectStage")
                return reply
            if command == "restoreConnectStage":
                self.assertEqual(arguments["request_id"], job["id"])
                self.assertEqual(arguments["fields"]["parameters"], self.supervisor._stage_parameters(job))
                restored = True
                return {"ok": True, "result": {"evidence": "retained_print_route_restored", "mutationsEnabled": True,
                    "physicalCapabilities": False, "printerCommandsExecuted": 0, "importInvoked": False}}
            if command == "inspectStage" and not restored:
                return {"ok": False, "state": "failed", "error": "dialogNotRecognized"}
            return original(command, **arguments)
        self.worker.request = request
        result = self.inspect(job)
        self.assertEqual(result["state"], "succeeded")
        self.assertEqual(calls, ["inspectStage", "capabilities", "restoreConnectStage", "inspectStage"])
        self.assertEqual(sum(c == "stagePackage" for c,_ in self.worker.calls), 1)
        self.assertFalse(any(c == "sendConnectReview" for c in calls))

    def test_restoration_proof_cannot_replace_package_inspection(self):
        job = self.prepare(); original = self.worker.request; calls = []
        def request(command, **arguments):
            calls.append(command)
            if command == "capabilities":
                reply = original(command, **arguments)
                reply["result"]["supportedCommands"].append("restoreConnectStage")
                return reply
            if command == "restoreConnectStage":
                return {"ok": True, "result": {"evidence": "retained_print_route_restored", "mutationsEnabled": True,
                    "physicalCapabilities": False, "printerCommandsExecuted": 0, "importInvoked": False}}
            if command == "inspectStage": return {"ok": False, "state": "failed"}
            return original(command, **arguments)
        self.worker.request = request
        with mock.patch("controller.server.supervisor._record_preparation_failure") as diagnostic:
            self.assertEqual(self.inspect(job)["state"], "uncertain")
            self.assertEqual(sum(call.args[0] == "inspectStage" for call in diagnostic.call_args_list), 2)
        self.assertEqual(calls.count("inspectStage"), 2)
        self.assertNotIn("stagePackage", calls)

    def test_reconciliation_transport_failures_log_exact_command_without_reimport(self):
        job = self.prepare(); original = self.worker.request
        for failing in ("inspectStage", "capabilities", "restoreConnectStage"):
            with self.subTest(command=failing):
                calls = []
                def request(command, **arguments):
                    calls.append(command)
                    if command == failing: raise SupervisorError("worker_timeout")
                    if command == "inspectStage": return {"ok": False, "state": "failed", "error": "dialogNotRecognized"}
                    reply = original(command, **arguments)
                    if command == "capabilities": reply["result"]["supportedCommands"].append("restoreConnectStage")
                    return reply
                self.worker.request = request
                with mock.patch("controller.server.supervisor._record_preparation_failure") as diagnostic:
                    self.assertEqual(self.inspect(job)["state"], "uncertain")
                    diagnostic.assert_any_call(failing, error=mock.ANY)
                self.assertNotIn("stagePackage", calls)
                self.assertNotIn("sendConnectReview", calls)

    def test_fresh_identity_has_unknown_state_cloud_and_no_physical_capabilities(self):
        report = self.supervisor.refresh()
        self.assertTrue(report["target_identity_verified"])
        status = self.service.status()
        self.assertEqual(status["printer"]["state"], "unknown")
        self.assertIsNone(status["printer"]["cloud_connected"])
        self.assertEqual({k for k, v in status["capabilities"].items() if v}, {"refresh_status", "prepare_print"})
        self.assertFalse(report["printer_report_time_verified"])

    def test_worker_advertisement_cannot_enable_unqualified_preparation_or_print(self):
        supervisor = self.make_supervisor(prepare=False)
        supervisor.refresh()
        self.assertEqual({k for k, v in self.service.status()["capabilities"].items() if v}, {"refresh_status"})
        with self.assertRaises(SupervisorError):
            WorkerSupervisor(self.service, self.worker, printer_id="synthetic-printer", printer_label="Synthetic H2C",
                             qualified_commands=("print",), adapter="connect", expected_printer_serial=SYNTHETIC_SERIAL)

    def test_identity_mismatch_stale_timestamp_version_and_process_are_rejected(self):
        identity = {"model": "H2C", "serialSHA256": "0" * 64, "firmware": "01.02.03.04", "accessoryModels": [], "accessoryFirmware": []}
        for changes in ({"deviceIdentity": identity}, {"observedAt": utc(self.clock.wall_time - 31)},
                        {"observedAt": utc(self.clock.wall_time + 6)}, {"observedAt": "not-a-time"},
                        {"adapter": {"id": CONNECT_ID, "version": "other"}}, {"processID": True},
                        {"processStartedAt": float("nan")}, {"processStartedAt": self.clock.wall_time + 1},
                        {"targetIdentityVerified": False}, {"mappingQualified": True}, {"physicalCapabilities": True},
                        {"artifactVerified": True}, {"printerCommandsExecuted": True}):
            self.worker.identity_changes = changes
            self.supervisor.refresh()
            self.assertIsNone(self.service.status()["printer"])
            self.assertFalse(any(self.service.status()["capabilities"].values()))

    def test_ledger_refresh_routes_to_about_and_keeps_identity_limits(self):
        self.supervisor.refresh()
        job, _ = self.service.submit(self.body("refresh_status"))
        completed = self.supervisor.run_next()
        self.assertEqual(completed["id"], job["id"])
        self.assertEqual(completed["state"], "succeeded")
        self.assertEqual(completed["result"]["evidence"], "status_observed")
        self.assertEqual(completed["result"]["details"]["observation_kind"], "connect_about_ui")
        self.assertIsNone(self.service.status()["printer"]["cloud_connected"])

    def test_import_remains_uncertain_and_same_id_inspection_can_prove_package_only(self):
        job = self.prepare()
        self.assertIsNone(self.supervisor.run_next())
        result = self.inspect(job)
        self.assertEqual(result["state"], "succeeded")
        self.assertEqual(result["result"]["evidence"], "package_opened")
        self.assertEqual(result["result"]["details"]["stage_request_id"], job["id"])
        self.assertFalse(result["result"]["details"]["send_performed"])
        self.assertFalse(result["result"]["details"]["review_presented"])
        self.assertEqual(len([c for c in self.worker.calls if c[0] == "stagePackage"]), 1)
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_initial_import_success_reply_never_claims_loaded_package(self):
        self.worker.initial_success = True
        job = self.prepare()
        self.assertEqual(self.service.get_job(job["id"])["error"]["code"], "connect_import_outcome_unverified")

    def test_missing_about_after_import_does_not_prevent_same_id_read_only_inspection(self):
        job = self.prepare()
        self.worker.identity_changes = {"targetIdentityVerified": False}
        self.supervisor.refresh()
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertIsNone(self.service.status()["printer"])
        self.assertEqual(self.inspect(job)["state"], "succeeded")
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertEqual(len([c for c in self.worker.calls if c[0] == "stagePackage"]), 1)

    def test_same_id_inspection_rejects_wrong_artifact_title_or_summary_and_acceptance(self):
        job = self.prepare()
        for changes in ({"artifactID": str(uuid.uuid4())}, {"artifactSHA256": "0" * 64}, {"artifactBytes": True},
                        {"stagedFilename": "other.gcode.3mf"}, {"packageSummaryVerified": False},
                        {"uniqueImportedFilenameVerified": False}, {"instanceBindingVerified": False},
                        {"candidateBasis": "uniqueGeneratedDocumentTitle"}, {"uniqueDocumentTitleVerified": True},
                        {"openRequestDelivered": True}, {"sendImplemented": True}, {"previewVerified": True},
                        {"reviewPresented": True}, {"acceptanceConfirmed": True}):
            self.worker.stage_changes = changes
            self.assertEqual(self.inspect(job)["state"], "uncertain")
        self.worker.stage_changes = {}
        self.assertEqual(self.inspect(job)["state"], "succeeded")
        self.assertEqual(len([c for c in self.worker.calls if c[0] == "stagePackage"]), 1)

    def test_inspection_requires_prior_attempt_and_same_fresh_process(self):
        job = self.prepare()
        saved = self.worker.attempts.pop(job["id"])
        self.assertEqual(self.inspect(job)["state"], "uncertain")
        self.worker.attempts[job["id"]] = saved
        for changes in ({"processID": 12346}, {"processStartedAt": self.clock.wall_time - 99},
                        {"observedAt": utc(self.clock.wall_time - 31)}, {"mutationsEnabled": True}, {"mappingQualified": True},
                        {"artifactVerified": False}, {"physicalCapabilities": True}):
            self.worker.stage_top_changes = changes
            self.assertEqual(self.inspect(job)["state"], "uncertain")

    def test_server_restart_inspects_original_attempt_without_import_replay(self):
        job = self.prepare()
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id,
                                         clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)
        self.supervisor = self.make_supervisor()
        self.supervisor.refresh()
        self.assertEqual(self.inspect(job)["state"], "succeeded")
        self.assertEqual(len([c for c in self.worker.calls if c[0] == "stagePackage"]), 1)

    def test_restart_without_about_uses_persisted_original_proof_without_readiness(self):
        job = self.prepare()
        attempts = self.root / "synthetic-connect-import-attempts.json"
        attempts.write_text(json.dumps(self.worker.attempts))
        original_imports = len([c for c in self.worker.calls if c[0] == "stagePackage"])
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id,
                                         clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time)
        self.worker = ConnectWorker(self)
        self.worker.attempts = json.loads(attempts.read_text())
        self.worker.identity_changes = {"targetIdentityVerified": False}  # About is absent in original Print scene.
        self.supervisor = self.make_supervisor()
        self.supervisor.refresh()
        self.assertIsNone(self.supervisor.connect_process)
        self.assertIsNone(self.service.status()["printer"])
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")

        # Empty cache must not skip pinned metadata or the original-attempt proof.
        self.worker.stage_top_changes = {"adapter": {"id": CONNECT_ID, "version": "other"}}
        self.assertEqual(self.inspect(job)["state"], "uncertain")
        self.worker.stage_top_changes = {}
        self.worker.stage_changes = {"instanceBindingVerified": False}
        self.assertEqual(self.inspect(job)["state"], "uncertain")
        self.worker.stage_changes = {}
        result = self.inspect(job)
        self.assertEqual(result["state"], "succeeded")
        self.assertEqual(result["result"]["details"]["stage_request_id"], job["id"])
        self.assertFalse(result["result"]["details"]["send_performed"])
        self.assertIsNone(self.supervisor.connect_process)
        self.assertIsNone(self.service.status()["printer"])
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertEqual(original_imports, 1)
        self.assertEqual([c for c in self.worker.calls if c[0] == "stagePackage"], [])


class ConnectConfigurationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.config = {"executable": "/synthetic/worker", "application": "/synthetic/Connect.app",
                       "executable_sha256": "a" * 64, "printer_id": "synthetic-printer", "printer_label": "Synthetic H2C"}

    def load(self, changes):
        path = self.root / "synthetic-worker.json"
        path.write_text(json.dumps({**self.config, **changes}))
        path.chmod(0o600)
        return load_worker_config(path)

    def test_original_config_is_unchanged_and_connect_requires_explicit_private_identity(self):
        self.assertEqual(self.load({}), self.config)
        loaded = self.load({"adapter": "connect", "expectedPrinterSerial": SYNTHETIC_SERIAL})
        self.assertEqual(loaded["adapter"], "connect")
        for changes in ({"adapter": "connect"}, {"adapter": "connect", "expectedPrinterSerial": "invalid"},
                        {"adapter": "other"}, {"expectedPrinterSerial": SYNTHETIC_SERIAL}):
            with self.assertRaises(SupervisorError):
                self.load(changes)


class ConnectProcessTests(unittest.TestCase):
    setUp = test_supervisor.ProcessTests.setUp

    def test_explicit_connect_cli_and_no_serial_in_process_arguments(self):
        self.helper.write_text("#!/usr/bin/python3\nimport json,sys\nr=json.loads(sys.stdin.readline())\nprint(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:]))))\n")
        self.helper.chmod(0o700)
        process = WorkerProcess(self.helper, self.app, hashlib.sha256(self.helper.read_bytes()).hexdigest(), adapter="connect")
        self.assertEqual(process.request("capabilities")["result"]["argv"], ["--application-path", str(self.app), "--adapter", "connect"])
        for command in ("print", "jog", "home", "ams_dry_start", "inventory", "permissions"):
            with self.assertRaises(SupervisorError):
                process.request(command)


if __name__ == "__main__":
    unittest.main()
