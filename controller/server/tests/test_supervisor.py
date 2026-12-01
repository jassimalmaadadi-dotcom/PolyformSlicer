import hashlib
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch
import uuid

from controller.server.service import ControllerService, KINDS, utc
import test_controller
from controller.server.supervised_server import load_worker_config
from controller.server.supervisor import SupervisorError, WorkerProcess, WorkerSupervisor


class ProcessTests(unittest.TestCase):
    def test_exiting_worker_group_must_be_gone_after_signal_denial(self):
        child = Mock(pid=123, **{"poll.return_value": 0})
        with patch("os.killpg", side_effect=[PermissionError(), ProcessLookupError()]) as signal_group:
            WorkerProcess._stop(child)
            self.assertEqual(signal_group.call_args.args, (child.pid, 0))
        with patch("os.killpg", side_effect=[PermissionError(), None]), self.assertRaises(PermissionError):
            WorkerProcess._stop(child)
        child.poll.return_value = None
        with patch("os.killpg", side_effect=PermissionError()), self.assertRaises(PermissionError):
            WorkerProcess._stop(child)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.app = self.root / "Studio ; $(not-a-command).app"
        self.app.mkdir()
        self.helper = self.root / "fixture worker"

    def process(self, body, timeout=2):
        self.helper.write_text("#!/usr/bin/python3\nimport json,sys,time,os\nr=json.loads(sys.stdin.readline())\n" + body + "\n")
        self.helper.chmod(0o700)
        return WorkerProcess(self.helper, self.app, hashlib.sha256(self.helper.read_bytes()).hexdigest(), timeout=timeout)

    def assertError(self, code, operation):
        with self.assertRaises(SupervisorError) as caught:
            operation()
        self.assertEqual(str(caught.exception), code)

    def test_exact_argv_and_correlated_single_response(self):
        process = self.process("print(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:]))))")
        reply = process.request("capabilities")
        self.assertEqual(reply["result"]["argv"], ["--application-path", str(self.app)])

    def test_read_only_selected_device_command_is_connect_only_and_has_no_send_flag(self):
        process = self.process("print(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:],command=r['command']))))")
        self.assertError("unsupported_worker_command", lambda: process.request("inspectConnectSelectedDevice"))
        process.adapter = "connect"; process.adapter_arguments = ["--adapter", "connect"]
        reply = process.request("inspectConnectSelectedDevice", fields={"expectedPrinterSerial": "SYNTHETIC12345", "expectedPrinterLabel": "Synthetic H2C"})
        self.assertEqual(reply["result"]["command"], "inspectConnectSelectedDevice")
        self.assertNotIn("--supervised-send", reply["result"]["argv"])

    def test_camera_source_inspection_is_read_only_studio_only(self):
        process = self.process("print(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:],command=r['command']))))")
        reply = process.request("inspectCameraSource", fields={"expectedPrinterLabel": "Synthetic H2C"})
        self.assertEqual(reply["result"]["command"], "inspectCameraSource")
        self.assertEqual(reply["result"]["argv"], ["--application-path", str(self.app)])
        self.assertError("unsupported_worker_command", lambda: process.request("inspectCameraSource", background_observation=True))
        process.adapter = "connect"; process.adapter_arguments = ["--adapter", "connect"]
        self.assertError("unsupported_worker_command", lambda: process.request("inspectCameraSource"))

    def test_motion_input_requires_private_explicit_local_configuration(self):
        process = self.process("print(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:]))))")
        for command in ("jog", "home"):
            self.assertError("unsupported_worker_command", lambda: process.request(command))
        qualification = self.root / "motion.json"; qualification.write_text('{}'); qualification.chmod(0o600)
        state = self.root / "motion-state"; state.mkdir(mode=0o700)
        qualification_sha = hashlib.sha256(qualification.read_bytes()).hexdigest()
        arguments = dict(motion_control=True, motion_qualification_path=qualification, motion_state_root=state,
                         motion_qualification_sha256=qualification_sha, motion_printer_serial="SYNTHETIC12345")
        qualified = WorkerProcess(self.helper, self.app, hashlib.sha256(self.helper.read_bytes()).hexdigest(), **arguments)
        # This fixture checks plumbing only. The genuine worker separately validates
        # the qualification contents and never accepts this empty fixture as authority.
        reply = qualified.request("home")
        self.assertEqual(reply["result"]["argv"], ["--application-path", str(self.app), "--motion-control", "true",
            "--motion-qualification-path", str(qualification), "--motion-state-root", str(state),
            "--motion-qualification-sha256", qualification_sha, "--motion-printer-serial", "SYNTHETIC12345"])
        qualification.write_text('{"changed":true}')
        self.assertError("motion_qualification_changed", lambda: qualified.request("home"))
        qualification.write_text('{}')
        qualification.chmod(0o644)
        self.assertError("private_motion_configuration_required", lambda: WorkerProcess(
            self.helper, self.app, hashlib.sha256(self.helper.read_bytes()).hexdigest(), **arguments))
        self.assertError("invalid_worker_configuration", lambda: WorkerProcess(
            self.helper, self.app, hashlib.sha256(self.helper.read_bytes()).hexdigest(), motion_control=True))
        self.assertError("invalid_worker_configuration", lambda: WorkerProcess(
            self.helper, self.app, hashlib.sha256(self.helper.read_bytes()).hexdigest(), adapter="connect", **arguments))

    def test_retained_stage_restoration_is_connect_only_and_has_no_send_flag(self):
        process = self.process("print(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:],command=r['command']))))")
        self.assertError("unsupported_worker_command", lambda: process.request("restoreConnectStage"))
        process.adapter = "connect"; process.adapter_arguments = ["--adapter", "connect"]
        reply = process.request("restoreConnectStage", fields={"expectedPrinterSerial": "SYNTHETIC12345"})
        self.assertEqual(reply["result"]["command"], "restoreConnectStage")
        self.assertNotIn("--supervised-send", reply["result"]["argv"])

    def test_correlated_uncertain_stage_reply_is_not_promoted_to_success(self):
        process = self.process("print(json.dumps(dict(version=1,requestId=r['requestId'],ok=False,state='uncertain',result=dict(evidence='open_request_delivered'))))")
        reply = process.request("stagePackage")
        self.assertFalse(reply["ok"])
        self.assertEqual(reply["state"], "uncertain")

    def test_no_relaunch_after_timeout(self):
        process = self.process("time.sleep(5)", timeout=0.1)
        start = time.monotonic()
        self.assertError("worker_timeout", lambda: process.request("permissions"))
        self.assertLess(time.monotonic() - start, 1.5)

    def test_optional_background_lamp_deadline_is_bounded_and_never_applies_to_mutations(self):
        process = self.process("time.sleep(5)", timeout=15)
        start = time.monotonic()
        self.assertError("worker_timeout", lambda: process.request("capabilities", background_observation=True))
        self.assertLess(time.monotonic() - start, 4)
        self.assertError("unsupported_worker_command", lambda: process.request("setChamberLight", background_observation=True))
        self.assertError("unsupported_worker_command", lambda: process.request("capabilities", background_observation=1))

    def test_cancellation_is_bounded(self):
        process = self.process("time.sleep(5)")
        cancel = threading.Event()
        timer = threading.Timer(0.05, cancel.set)
        timer.start()
        self.addCleanup(timer.cancel)
        start = time.monotonic()
        self.assertError("worker_cancelled", lambda: process.request("inventory", cancel=cancel))
        self.assertLess(time.monotonic() - start, 1.5)

    def test_cancellation_after_pipes_close_is_bounded(self):
        process = self.process("os.close(0); os.close(1); os.close(2); time.sleep(5)")
        cancel = threading.Event()
        timer = threading.Timer(0.10, cancel.set)
        timer.start()
        self.addCleanup(timer.cancel)
        start = time.monotonic()
        self.assertError("worker_cancelled", lambda: process.request("inventory", cancel=cancel))
        self.assertLess(time.monotonic() - start, 1.5)

    def test_orphaned_pipe_writer_is_bounded(self):
        process = self.process("pid=os.fork()\nif pid == 0: time.sleep(5)\nelse: os._exit(0)", timeout=0.15)
        start = time.monotonic()
        self.assertError("worker_timeout", lambda: process.request("inventory"))
        self.assertLess(time.monotonic() - start, 1.5)

    def test_output_caps_and_no_raw_errors(self):
        for target, count in (("stdout", 65537), ("stderr", 16385)):
            process = self.process("sys.%s.write('private-value' * %d); sys.%s.flush()" % (target, count, target))
            self.assertError("worker_output_limit", lambda: process.request("inventory"))

    def test_wrong_id_duplicate_lines_and_malformed_json_rejected(self):
        for body, error in (("print('{}')", "uncorrelated_worker_response"),
                            ("print('not-json')", "invalid_worker_response"),
                            ("print('{}\\n{}')", "invalid_worker_response")):
            self.assertError(error, lambda: self.process(body).request("permissions"))

    def test_helper_mutation_and_symlink_rejected(self):
        process = self.process("pass")
        self.helper.write_text(self.helper.read_text() + "# changed\n")
        self.assertError("worker_build_changed", lambda: process.request("capabilities"))
        link = self.root / "linked-worker"
        link.symlink_to(self.helper)
        self.assertError("noncanonical_worker_path", lambda: WorkerProcess(link, self.app, "a" * 64))

    def test_invalid_request_never_starts_process(self):
        process = self.process("raise Exception('must not run')")
        self.assertError("invalid_worker_request", lambda: process.request("inventory", request_id="not-uuid"))
        self.assertError("invalid_worker_request", lambda: process.request("inventory", fields={"command": "print"}))
        self.assertError("invalid_worker_request", lambda: process.request("inventory", fields={1: "invalid"}))
        self.assertError("worker_request_limit", lambda: process.request("inventory", fields={"x": "a" * 16384}))

    def test_private_config_fifo_rejected_without_blocking(self):
        fifo = self.root / "worker-config"
        os.mkfifo(fifo, 0o600)
        start = time.monotonic()
        self.assertError("private_worker_config_required", lambda: load_worker_config(fifo))
        self.assertLess(time.monotonic() - start, 0.5)


class SyntheticWorker:
    def __init__(self, fixture):
        self.fixture = fixture
        self.changes = {}
        self.outcome = None
        self.calls = []

    def request(self, command, **arguments):
        self.calls.append((command, arguments))
        if command == "capabilities":
            return {"ok": True, "result": {"mutationsEnabled": True, "supportedCommands": ["inspectDevice", *KINDS]}}
        if command not in ("inspectDevice", "refresh_status"):
            self.fixture.assertEqual(self.fixture.service.get_job(arguments["request_id"])["state"], "running")
            if isinstance(self.outcome, Exception):
                raise self.outcome
            return self.outcome
        observation = {"snapshotID": str(uuid.uuid4()), "capturedAt": utc(self.fixture.now), "sceneVerified": True,
                       "selectedPrinterVerified": True, "selectedPrinterLabel": "Synthetic printer", "onlineVerified": True,
                       "onlineEvidence": "studioReportedWeakSignal", "noConnectionErrorBannerVerified": True,
                       "phaseIsSubmissionAcceptance": False,
                       "cloudConnectionVerified": False, "idleVerified": False, "observedJobPhase": "finished",
                       "capabilities": {k: k == "refresh_status" for k in KINDS}, **self.changes}
        if command == "refresh_status":
            self.fixture.assertEqual(self.fixture.service.get_job(arguments["request_id"])["state"], "running")
            self.fixture.assertEqual(arguments["fields"]["expectedPrinterLabel"], "Synthetic printer")
        return {"ok": True, "result": {"mutationsEnabled": False,
                "evidence": "status_observed" if command == "refresh_status" else "device_scene_observed",
                "deviceInspection": observation}}


class SupervisorTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.now = 1800000000
        self.service = ControllerService(Path(self.temp.name) / "state", str(uuid.uuid4()), wall=lambda: self.now)
        self.addCleanup(self.service.close)
        self.identity_clock = type("SyntheticClock", (), {"wall_time": property(lambda _: self.now), "monotonic": property(lambda _: self.service.clock())})()
        self.identity_monitor = test_controller.SyntheticAuthenticatedIdentityMonitor(self.service, self.identity_clock)
        self.service._native_model_sink = self.identity_monitor
        self.addCleanup(self.identity_monitor.close)
        self.worker = SyntheticWorker(self)
        self.supervisor = WorkerSupervisor(self.service, self.worker, printer_id="synthetic-id", printer_label="Synthetic printer",
                                           qualified_commands=("refresh_status",))

    def job(self, kind="refresh_status"):
        body = {"id": str(uuid.uuid4()), "controller_id": self.service.controller_id, "session_id": self.service.session_id,
                "kind": kind, "printer_id": "synthetic-id", "parameters": {} if kind == "refresh_status" else {"axis": "x", "distance_mm": 1}}
        return self.service.submit(json.dumps(body).encode())[0]

    def test_target_online_observation_enables_read_only_and_not_idle(self):
        self.supervisor.refresh()
        status = self.service.status()
        self.assertEqual(status["capabilities"], {**{k: k == "refresh_status" for k in KINDS},
            "supervised_print_check": False, "supervised_dispatch_authorize": False, "paired_print_confirmation": False,
            "camera": False, "camera_h264_live": False, "print_notifications": False})
        self.assertEqual(status["printer"]["state"], "finished")
        self.assertIsNone(status["printer"]["cloud_connected"])
        self.assertFalse(self.supervisor.last_diagnostic["printer_report_time_verified"])

    def test_scene_only_offline_stale_wrong_target_or_future_evidence_rejected(self):
        for changes in ({"onlineVerified": False}, {"sceneVerified": False}, {"selectedPrinterLabel": "Other"},
                        {"noConnectionErrorBannerVerified": False}, {"noConnectionErrorBannerVerified": None},
                        {"capturedAt": utc(self.now - 31)}, {"capturedAt": utc(self.now + 6)},
                        {"idleVerified": True}, {"cloudConnectionVerified": True}, {"phaseIsSubmissionAcceptance": True},
                        {"capabilities": {k: True for k in KINDS}}):
            self.worker.changes = changes
            self.supervisor.refresh()
            self.assertFalse(any(self.service.status()["capabilities"].values()))
            self.assertIsNone(self.service.status()["printer"])

    def test_idle_panel_text_never_means_independent_idle(self):
        self.worker.changes = {"observedJobPhase": "idle"}
        self.supervisor.refresh()
        self.assertEqual(self.service.status()["printer"]["state"], "unknown")

    def test_only_qualified_weak_signal_evidence_is_accepted(self):
        for evidence in ("studioReportedSignal", "unverified", "studioReportedStrongSignal", None):
            self.worker.changes = {"onlineEvidence": evidence}
            self.supervisor.refresh()
            self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.worker.changes = {"onlineEvidence": "studioReportedWeakSignal"}
        self.supervisor.refresh()
        self.assertTrue(self.service.status()["capabilities"]["refresh_status"])

    def test_claim_then_refresh_completion_preserves_ui_evidence(self):
        self.supervisor.refresh()
        job = self.job()
        result = self.supervisor.run_next()
        self.assertEqual(result["id"], job["id"])
        self.assertEqual(result["state"], "succeeded")
        self.assertEqual(result["result"]["evidence"], "status_observed")
        self.assertEqual(result["result"]["details"]["observation_kind"], "studio_ui_capture")
        self.assertFalse(result["result"]["details"]["printer_report_time_verified"])
        self.assertIsNone(self.supervisor.run_next())

    def test_default_policy_executes_nothing(self):
        default = WorkerSupervisor(self.service, self.worker, printer_id="synthetic-id", printer_label="Synthetic printer")
        default.refresh()
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertIsNone(default.run_next())

    def test_read_only_failed_reobservation_not_success(self):
        self.supervisor.refresh()
        self.job()
        self.worker.changes = {"onlineVerified": False}
        result = self.supervisor.run_next()
        self.assertEqual(result["state"], "failed")
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertIsNone(self.service.status()["printer"])

    def test_explicit_future_action_transport_loss_is_uncertain_never_replayed(self):
        self.supervisor.qualified_commands = frozenset(("jog",))
        self.identity_monitor.report()
        self.service.worker_update(self.supervisor.worker_id, {k: k == "jog" for k in KINDS},
            {"id": "synthetic-id", "name": "Synthetic printer", "state": "idle", "observed_at": utc(self.now), "cloud_connected": True, "identity": {"schema_version": 1, "serial_sha256": self.identity_monitor.serial, "source": "connect_selected_device_ui"}})
        self.job("jog")
        self.worker.outcome = SupervisorError("worker_timeout")
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(len([c for c, _ in self.worker.calls if c == "jog"]), 1)

    def test_explicit_future_action_preaction_rejection_is_failed(self):
        self.supervisor.qualified_commands = frozenset(("jog",))
        self.identity_monitor.report()
        self.service.worker_update(self.supervisor.worker_id, {k: k == "jog" for k in KINDS},
            {"id": "synthetic-id", "name": "Synthetic printer", "state": "idle", "observed_at": utc(self.now), "cloud_connected": True, "identity": {"schema_version": 1, "serial_sha256": self.identity_monitor.serial, "source": "connect_selected_device_ui"}})
        self.job("jog")
        self.worker.outcome = {"ok": False, "state": "failed", "error": "unverifiedAction"}
        self.assertEqual(self.supervisor.run_next()["state"], "failed")


if __name__ == "__main__":
    unittest.main()
