"""Synthetic selection observation and failure recovery. No real client/printer."""
import copy
import hashlib
import unittest
import uuid

from controller.server.service import KINDS, utc, ControllerError
from controller.server.supervisor import SupervisorError, WorkerSupervisor
import test_controller
from test_connect_preparation import ConnectWorker, SYNTHETIC_SERIAL


class SelectedWorker(ConnectWorker):
    def __init__(self, fixture):
        super().__init__(fixture)
        self.changes = {}
        self.selection_ok = True

    def payload(self):
        value = {**self.metadata(), "evidence": "connect_selected_device_observed", "physicalCapabilities": False,
                 "mutationsEnabled": False, "artifactVerified": False, "mappingQualified": False, "printerCommandsExecuted": 0,
                 "selectedDevice": {"schemaVersion": 1, "serialSHA256": hashlib.sha256(SYNTHETIC_SERIAL.encode()).hexdigest(),
                    "rendererRouteVerified": True, "selectedPrinterLabelVerified": True, "onlineReported": True, "sceneStable": True}}
        value.update(copy.deepcopy(self.changes))
        return value

    def request(self, command, **arguments):
        if command == "capabilities":
            value = super().request(command, **arguments)
            value["result"]["supportedCommands"].append("inspectConnectSelectedDevice")
            return value
        if command != "inspectConnectSelectedDevice":
            return super().request(command, **arguments)
        self.calls.append((command, arguments))
        self.fixture.assertEqual(arguments["fields"], {"expectedPrinterSerial": SYNTHETIC_SERIAL, "expectedPrinterLabel": "Synthetic H2C"})
        return {"version": 1, "requestId": str(uuid.uuid4()), "ok": self.selection_ok,
                "state": "succeeded" if self.selection_ok else "failed", "result": self.payload()}


class SelectedDeviceTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.worker = SelectedWorker(self)
        self.supervisor = WorkerSupervisor(self.service, self.worker, printer_id="synthetic-printer", printer_label="Synthetic H2C",
            qualified_commands=("refresh_status", "prepare_print"), adapter="connect", expected_printer_serial=SYNTHETIC_SERIAL)

    def test_normal_device_page_needs_no_about_navigation_and_never_publishes_physical_readiness(self):
        result = self.supervisor.refresh()
        self.assertEqual([c for c,_ in self.worker.calls], ["capabilities", "inspectConnectSelectedDevice"])
        self.assertEqual(result["observation_kind"], "connect_selected_device_ui")
        self.assertFalse(result["printer_report_time_verified"])
        report = self.service.status()
        self.assertEqual(report["printer"]["state"], "unknown")
        self.assertIsNone(report["printer"]["cloud_connected"])
        self.assertEqual(report["printer"]["identity"], {"schema_version":1,
            "serial_sha256":hashlib.sha256(SYNTHETIC_SERIAL.encode()).hexdigest(), "source":"connect_selected_device_ui"})
        self.assertTrue(report["capabilities"]["refresh_status"])
        self.assertTrue(report["capabilities"]["prepare_print"])
        self.assertFalse(any(report["capabilities"][k] for k in KINDS if k not in ("refresh_status", "prepare_print")))

    def test_missing_device_scene_falls_back_to_reading_existing_about_without_navigation(self):
        self.worker.selection_ok = False
        self.assertEqual(self.supervisor.refresh()["observation_kind"], "connect_about_ui")
        self.assertEqual([c for c,_ in self.worker.calls], ["capabilities", "inspectConnectSelectedDevice", "inspectConnectAbout"])
        self.assertEqual(self.service.status()["printer"]["identity"]["source"], "connect_about_ui")

    def test_optional_identity_is_strict_and_does_not_renew_old_feature_observation(self):
        self.supervisor.refresh(); report=self.service.status()
        printer=copy.deepcopy(report["printer"])
        for proof in (None, {}, {**printer["identity"], "schema_version":True},
                {**printer["identity"], "serial_sha256":"A"*64}, {**printer["identity"], "source":"name-match"},
                {**printer["identity"], "extra":True}):
            with self.subTest(proof=proof), self.assertRaises(ControllerError):
                self.service.worker_update(self.supervisor.worker_id, report["capabilities"], {**printer,"identity":proof})
        self.clock.tick(31)
        self.assertEqual(self.service.status()["printer"]["identity"], printer["identity"])
        self.assertFalse(self.service.status()["capabilities"]["prepare_print"])
        legacy={k:v for k,v in printer.items() if k!="identity"}
        self.service.worker_update(self.supervisor.worker_id, {}, legacy)
        self.assertNotIn("identity",self.service.status()["printer"])

    def test_offline_label_keeps_paired_identity_and_monitoring_but_disables_preparation(self):
        value = self.worker.payload()["selectedDevice"]; value["onlineReported"] = False
        self.worker.changes = {"selectedDevice": value}
        result = self.supervisor.refresh(); report = self.service.status()
        self.assertFalse(result["online_label_reported"])
        self.assertEqual(report["printer"]["id"], "synthetic-printer")
        self.assertTrue(report["capabilities"]["refresh_status"])
        self.assertFalse(report["capabilities"]["prepare_print"])

    def test_malformed_wrong_target_or_unsafe_claim_is_not_masked_by_about_fallback(self):
        base = self.worker.payload()["selectedDevice"]
        selected_changes = [{"serialSHA256": "0"*64}, {"rendererRouteVerified": False}, {"sceneStable": False},
            {"selectedPrinterLabelVerified": False}, {"schemaVersion": True}, {"onlineReported": 1}, {"extra": True}]
        outer_changes = [{"mutationsEnabled": True}, {"physicalCapabilities": True}, {"artifactVerified": True},
            {"mappingQualified": True}, {"printerCommandsExecuted": True}, {"printerCommandsExecuted": 1},
            {"extra": True}, {"observedAt": utc(self.clock.wall_time-31)}, {"observedAt": utc(self.clock.wall_time+6)},
            {"processID": True}, {"processStartedAt": float("nan")}, {"adapter": {"id": "foreign", "version": "other"}}]
        for changes in [{"selectedDevice": {**base, **c}} for c in selected_changes] + outer_changes:
            with self.subTest(changes=changes):
                self.worker.changes=changes; self.worker.calls.clear()
                self.supervisor.refresh()
                self.assertIsNone(self.service.status()["printer"])
                self.assertFalse(any(self.service.status()["capabilities"].values()))
                self.assertNotIn("inspectConnectAbout", [c for c,_ in self.worker.calls])

    def test_missing_observation_fields_and_invalid_snapshot_id_are_rejected(self):
        for missing in self.worker.payload():
            with self.subTest(missing=missing):
                value=self.worker.payload(); value.pop(missing)
                with self.assertRaises(SupervisorError):
                    self.supervisor._publish_connect_selected_device(value, str(uuid.uuid4()))
        with self.assertRaises(SupervisorError):
            self.supervisor._publish_connect_selected_device(self.worker.payload(), "invalid")

    def test_periodic_observation_does_not_submit_reconcile_or_change_existing_unknown_outcome(self):
        self.ready()
        job,_ = self.service.submit(self.body("home"))
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        self.service.complete(job["id"], claim["claim_token"], "uncertain", error="outcome_unknown")
        before = self.service.get_job(job["id"])
        self.supervisor.refresh(); self.clock.tick(5); self.supervisor.refresh()
        self.assertEqual(self.service.get_job(job["id"]), before)
        self.assertEqual([c for c,_ in self.worker.calls], ["capabilities", "inspectConnectSelectedDevice"]*2)

    def test_lost_scene_then_return_restores_monitoring_without_any_command(self):
        self.supervisor.refresh()
        self.worker.selection_ok=False; self.worker.identity_changes={"targetIdentityVerified": False}
        self.supervisor.refresh(); self.assertIsNone(self.service.status()["printer"])
        self.clock.tick(5); self.worker.selection_ok=True
        self.supervisor.refresh()
        self.assertEqual(self.service.status()["printer"]["id"], "synthetic-printer")
        self.assertTrue(all(c in ("capabilities", "inspectConnectSelectedDevice", "inspectConnectAbout") for c,_ in self.worker.calls))
