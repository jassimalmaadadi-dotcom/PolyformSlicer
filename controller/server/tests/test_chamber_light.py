import hashlib
import json
from pathlib import Path
import tempfile
import unittest
import uuid

from controller.server.service import ControllerError, ControllerService, KINDS, timestamp, utc
from controller.server.supervisor import SupervisorError, WorkerProcess, WorkerSupervisor
from controller.server.supervised_server import load_worker_config


class Primary:
    adapter = "connect"
    executable = Path("/synthetic/pinned-worker")
    expected_sha = "a" * 64
    supervised_send = False

    def __init__(self):
        self.calls = []

    def request(self, command, **arguments):
        self.calls.append((command, arguments))
        if command == "capabilities":
            return {"ok": True, "result": {"mutationsEnabled": False, "supportedCommands": ["inspectConnectAbout"]}}
        raise SupervisorError("synthetic_about_unavailable")


class Lamp(Primary):
    adapter = "studio"

    def __init__(self, fixture, enabled=True):
        super().__init__()
        self.fixture, self.lamp_control = fixture, enabled
        self.current = "off"
        self.read_failure = False
        self.unknown = False
        self.transport_failure = False
        self.changes = {}

    def request(self, command, **arguments):
        self.calls.append((command, arguments))
        request_id = arguments.get("request_id", str(uuid.uuid4()))
        if command == "capabilities":
            return {"ok": True, "result": {"mutationsEnabled": False, "lampControlConfigured": self.lamp_control,
                "supportedCommands": ["inspectChamberLight"] + (["setChamberLight"] if self.lamp_control else [])}}
        fields = arguments["fields"]
        self.fixture.assertEqual(fields["printerId"], "printer-a")
        self.fixture.assertEqual(fields["expectedPrinterLabel"], "Synthetic H2C")
        if command == "inspectChamberLight" and self.read_failure:
            raise SupervisorError("synthetic_read_failed")
        value = {"schemaVersion": 1, "requestID": request_id, "printerID": "printer-a",
                 "selectedPrinterLabelVerified": True, "onlineVerified": True, "state": self.current,
                 "observedAt": utc(self.fixture.wall), "processID": 700, "windowID": 44,
                 "inputAttempted": False, "desiredState": None, "initialState": self.current, "outcome": "observed"}
        if command == "setChamberLight":
            self.fixture.assertEqual(self.fixture.service.get_job(request_id)["state"], "running")
            self.fixture.assertIsNotNone(self.fixture.service.db.execute("SELECT binding FROM job_chamber_light WHERE job=?", (request_id,)).fetchone())
            self.fixture.assertEqual(set(fields), {"printerId", "expectedPrinterLabel", "parameters"})
            self.fixture.assertEqual(set(fields["parameters"]), {"on"})
            self.fixture.assertIs(type(fields["parameters"]["on"]), bool)
            if self.transport_failure:
                raise SupervisorError("synthetic_lost_reply")
            desired = "on" if fields["parameters"]["on"] else "off"
            value.update(desiredState=desired, inputAttempted=self.current != desired,
                         state=desired, outcome="already_desired" if self.current == desired else "state_observed")
            if self.unknown:
                value.update(state=None, observedAt=None, outcome="unknown", inputAttempted=True)
            else:
                self.current = desired
            value.update(self.changes)
        payload = {"mutationsEnabled": False, "lampControlConfigured": self.lamp_control,
                   "evidence": "chamber_light_observed", "chamberLight": value}
        return {"version": 1, "requestId": request_id, "ok": not (command == "setChamberLight" and self.unknown),
                "state": "uncertain" if command == "setChamberLight" and self.unknown else "succeeded", "result": payload}


class ChamberLightTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.clock, self.wall = 100.0, 1_800_000_000.0
        self.controller_id = str(uuid.uuid4())
        self.service = ControllerService(self.root / "state", self.controller_id, clock=lambda: self.clock, wall=lambda: self.wall)
        self.addCleanup(lambda: self.service.close())
        self.primary, self.lamp = Primary(), Lamp(self)
        self.supervisor = self.make_supervisor()
        self.publish_primary()
        self.supervisor._refresh_chamber_light()

    def make_supervisor(self, qualified=True, lamp=None):
        return WorkerSupervisor(self.service, self.primary, printer_id="printer-a", printer_label="Synthetic H2C",
            qualified_commands=("refresh_status",), adapter="connect", expected_printer_serial="SYNTHETIC12345",
            lamp_process=self.lamp if lamp is None else lamp, lamp_control_qualified=qualified)

    def test_failed_background_lamp_read_backs_off_without_suppressing_primary_refresh(self):
        calls = []
        def primary():
            calls.append(self.clock); self.publish_primary()
            return {"category": "connect_selected_device_observed"}
        self.supervisor._refresh_primary = primary
        self.lamp.read_failure = True; self.lamp.calls.clear()
        self.supervisor.refresh()
        self.assertEqual([command for command, _ in self.lamp.calls], ["capabilities", "inspectChamberLight"])
        self.assertTrue(all(arguments.get('background_observation') is True for _, arguments in self.lamp.calls))
        for _ in range(5):
            self.clock += 5; self.supervisor.refresh()
        self.assertEqual(len(calls), 6); self.assertEqual(len(self.lamp.calls), 2)
        self.clock += 5; self.supervisor.refresh()
        self.assertEqual(len(calls), 7); self.assertEqual(len(self.lamp.calls), 4)
        self.assertEqual(self.service.db.execute('SELECT count(*) FROM jobs').fetchone()[0], 0)

    def publish_primary(self, *, printer=True, target="printer-a"):
        self.service.worker_update(self.supervisor.worker_id, {k: k == "refresh_status" for k in KINDS},
            {"id": target, "name": "Synthetic H2C", "state": "printing", "observed_at": utc(self.wall), "cloud_connected": None} if printer else None)

    def body(self, on=True):
        return {"id": str(uuid.uuid4()), "controller_id": self.controller_id, "session_id": self.service.session_id,
                "kind": "set_chamber_light", "printer_id": "printer-a", "parameters": {"on": on}}

    def create(self, body):
        return self.service.submit(json.dumps(body).encode())

    def sets(self):
        return [x for x in self.lamp.calls if x[0] == "setChamberLight"]

    def test_status_has_typed_light_and_does_not_publish_print_or_idle_cloud(self):
        status = self.service.status()
        self.assertTrue(status["capabilities"]["set_chamber_light"])
        self.assertFalse(status["capabilities"]["print"])
        self.assertFalse(status["capabilities"]["supervised_print_check"])
        self.assertFalse(status["capabilities"]["supervised_dispatch_authorize"])
        self.assertEqual(status["printer"]["state"], "printing")
        self.assertIsNone(status["printer"]["cloud_connected"])
        self.assertEqual(set(status["chamber_light"]), {"schema_version", "printer_id", "name", "state", "observed_at", "process_id", "window_id", "selected_printer_label_verified", "online_verified"})
        self.assertEqual(status["chamber_light"]["name"], self.supervisor.printer_label)
        self.assertEqual(status["chamber_light"]["state"], "off")

    def test_optional_name_is_qualified_configured_label_and_rejects_unsafe_text(self):
        snapshot = dict(self.service.status()["chamber_light"])
        for value in ["", "Synthetic\nH2C", "x" * 257, None, True]:
            invalid = dict(snapshot, name=value)
            with self.assertRaises(ControllerError):
                self.service.publish_chamber_light(self.supervisor.worker_id, invalid, qualified=True)
        self.assertEqual(self.service.status()["chamber_light"]["name"], "Synthetic H2C")
        legacy = dict(snapshot); del legacy["name"]
        self.service.publish_chamber_light(self.supervisor.worker_id, legacy, qualified=True)
        self.assertNotIn("name", self.service.status()["chamber_light"])

    def test_periodic_secondary_read_survives_missing_primary_without_any_input(self):
        self.supervisor.refresh()
        status = self.service.status()
        self.assertIsNone(status["printer"])
        self.assertTrue(status["worker"]["connected"])
        self.assertTrue(status["capabilities"]["set_chamber_light"])
        self.assertFalse(status["capabilities"]["print"])
        self.assertEqual(self.sets(), [])
        self.assertEqual([x[0] for x in self.lamp.calls], ["capabilities", "inspectChamberLight"] * 2)
        job, _ = self.create(self.body())
        self.assertEqual(self.supervisor.run_next()["state"], "succeeded")
        self.assertEqual(len(self.sets()), 1)
        self.assertEqual(self.service.get_job(job["id"])["kind"], "set_chamber_light")

    def test_absent_qualification_and_private_worker_flag_never_admit(self):
        self.supervisor = self.make_supervisor(qualified=False)
        self.publish_primary(); self.supervisor._refresh_chamber_light()
        self.assertIsNotNone(self.service.status()["chamber_light"])
        self.assertFalse(self.service.status()["capabilities"]["set_chamber_light"])
        with self.assertRaises(ControllerError): self.create(self.body())
        self.assertEqual(self.sets(), [])
        self.lamp.lamp_control = False
        with self.assertRaises(SupervisorError): self.make_supervisor(qualified=True)

    def test_parameters_artifacts_print_refs_and_unknown_keys_are_rejected(self):
        for values in ({}, {"on": 1}, {"on": "true"}, {"on": None}, {"on": True, "extra": 0}):
            body = self.body(); body["parameters"] = values
            with self.assertRaises(ControllerError): self.create(body)
        for field in ("artifact_id", "print_review", "mode", "dispatch_authorization", "artifactPath"):
            body = self.body(); body[field] = None
            with self.assertRaises(ControllerError): self.create(body)
        self.assertEqual(self.sets(), [])

    def test_lamp_only_exemption_keeps_session_target_worker_and_capability_gates(self):
        for field, value in (("printer_id", "other"), ("session_id", str(uuid.uuid4())), ("controller_id", str(uuid.uuid4()))):
            body = self.body(); body[field] = value
            with self.assertRaises(ControllerError): self.create(body)
        self.publish_primary(target="different")
        self.assertFalse(self.service.status()["capabilities"]["set_chamber_light"])
        with self.assertRaises(ControllerError): self.create(self.body())
        self.publish_primary(); self.supervisor._refresh_chamber_light()
        self.clock += 15; self.wall += 15
        self.assertIsNone(self.service.status()["chamber_light"])
        self.assertFalse(self.service.status()["capabilities"]["set_chamber_light"])
        with self.assertRaises(ControllerError): self.create(self.body())

    def test_successful_change_is_durable_bound_once_and_has_exact_result(self):
        body = self.body(); job, created = self.create(body); self.assertTrue(created)
        complete = self.supervisor.run_next()
        self.assertEqual(complete["state"], "succeeded")
        self.assertEqual(complete["result"]["evidence"], "chamber_light_observed")
        details = complete["result"]["details"]
        self.assertEqual(set(details), {"schema_version", "job_id", "printer_id", "desired_state", "initial_state", "state", "observed_at", "process_id", "window_id", "input_attempted", "outcome", "selected_printer_label_verified", "online_verified"})
        self.assertEqual(details["job_id"], job["id"]); self.assertEqual(details["desired_state"], "on")
        self.assertTrue(details["input_attempted"]); self.assertEqual(details["outcome"], "state_observed")
        self.assertEqual(self.service.status()["chamber_light"]["state"], "on")
        recovered, created = self.create(body)
        self.assertFalse(created); self.assertEqual(recovered, complete); self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(len(self.sets()), 1); self.assertEqual(self.primary.calls, [])

    def test_already_desired_is_success_without_input(self):
        self.create(self.body(on=False))
        complete = self.supervisor.run_next()
        self.assertEqual(complete["state"], "succeeded")
        self.assertFalse(complete["result"]["details"]["input_attempted"])
        self.assertEqual(complete["result"]["details"]["outcome"], "already_desired")

    def test_unknown_after_input_retains_null_readback_and_blocks_blind_retry(self):
        body = self.body(); self.create(body); self.lamp.unknown = True
        complete = self.supervisor.run_next()
        self.assertEqual(complete["state"], "uncertain")
        self.assertIsNone(complete["result"]["details"]["state"])
        self.assertIsNone(complete["result"]["details"]["observed_at"])
        self.assertTrue(complete["result"]["details"]["input_attempted"])
        self.assertIsNone(self.service.status()["chamber_light"])
        self.lamp.unknown = False; self.supervisor._refresh_chamber_light()
        with self.assertRaises(ControllerError): self.create(self.body())
        self.assertEqual(self.create(body)[0], complete)
        self.assertIsNone(self.supervisor.run_next()); self.assertEqual(len(self.sets()), 1)

    def test_lost_reply_and_restart_keep_same_uuid_without_reexecution(self):
        body = self.body(); self.create(body); self.lamp.transport_failure = True
        complete = self.supervisor.run_next(); self.assertEqual(complete["state"], "uncertain")
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, clock=lambda: self.clock, wall=lambda: self.wall)
        restarted = self.service
        recovered, created = restarted.submit(json.dumps(body).encode())
        self.assertFalse(created); self.assertEqual(recovered["id"], complete["id"]); self.assertEqual(recovered["state"], "uncertain")
        self.assertEqual(restarted.db.execute("SELECT COUNT(*) FROM job_chamber_light").fetchone()[0], 1)
        self.assertIsNone(restarted.status()["chamber_light"]); self.assertFalse(restarted.status()["capabilities"]["set_chamber_light"])
        self.assertEqual(len(self.sets()), 1)

    def test_read_failure_removes_observation_and_fails_before_mutation(self):
        self.lamp.read_failure = True
        self.supervisor._refresh_chamber_light()
        self.assertIsNone(self.service.status()["chamber_light"])
        self.assertFalse(self.service.status()["capabilities"]["set_chamber_light"])
        self.lamp.read_failure = False; self.supervisor._refresh_chamber_light()
        self.create(self.body()); self.lamp.read_failure = True
        self.assertEqual(self.supervisor.run_next()["state"], "failed")
        self.assertEqual(self.sets(), [])

    def test_changed_claim_context_is_not_dispatched(self):
        self.create(self.body()); self.publish_primary(target="other")
        self.assertIsNone(self.supervisor.run_next()); self.assertEqual(self.sets(), [])

    def test_malformed_and_changed_result_cannot_be_promoted(self):
        for changes in ({"requestID": str(uuid.uuid4())}, {"printerID": "other"}, {"desiredState": "off"}, {"processID": 701},
                        {"windowID": True}, {"initialState": "on"}, {"selectedPrinterLabelVerified": False}, {"onlineVerified": False},
                        {"observedAt": utc(self.wall - 16)}, {"inputAttempted": 1}, {"outcome": "observed"}):
            with self.subTest(changes=changes):
                self.lamp.current = "off"; self.lamp.changes = changes; self.supervisor._refresh_chamber_light()
                job, _ = self.create(self.body())
                self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
                # Separate synthetic target queue for the next malformed case.
                self.service.db.execute("DELETE FROM jobs WHERE id=?", (job["id"],))
                self.lamp.changes = {}

    def test_print_uncertainty_is_not_resolved_or_relaxed_by_lamp_success(self):
        print_id = str(uuid.uuid4())
        self.service.db.execute("INSERT INTO jobs(id,body_sha,kind,printer,parameters,state,created,expires,updated) VALUES(?,?,?,?,?,?,?,?,?)",
            (print_id, "a" * 64, "print", "printer-a", "{}", "uncertain", self.wall, self.wall + 300, self.wall))
        self.create(self.body()); self.assertEqual(self.supervisor.run_next()["state"], "succeeded")
        self.assertEqual(self.service.get_job(print_id)["state"], "uncertain")
        self.assertTrue(self.service.startup_navigation_blocked())
        self.service.worker_update(self.supervisor.worker_id, {k: True for k in KINDS},
            {"id": "printer-a", "name": "Synthetic H2C", "state": "idle", "observed_at": utc(self.wall), "cloud_connected": True})
        home = self.body(); home["kind"] = "home"; home["parameters"] = {"axes": ["x", "y", "z"]}
        with self.assertRaises(ControllerError) as caught: self.create(home)
        self.assertEqual(caught.exception.code, "printer_action_unresolved")

    def test_service_rejects_bare_or_unbound_lamp_completion(self):
        job, _ = self.create(self.body()); claim = self.service.claim_next(self.supervisor.worker_id)
        self.service.mark_running(job["id"], claim["claim_token"])
        with self.assertRaises(ControllerError):
            self.service.complete(job["id"], claim["claim_token"], "succeeded", {"evidence": "chamber_light_observed"})

    def test_actual_swift_encoded_inspect_and_uncertain_envelopes_validate_unchanged(self):
        fixtures = Path(__file__).with_name("fixtures")
        observed = json.loads((fixtures / "chamber-light-observed.json").read_bytes())
        unknown = json.loads((fixtures / "chamber-light-unknown.json").read_bytes())
        self.supervisor.printer_id = observed["result"]["chamberLight"]["printerID"]
        self.wall = timestamp(observed["result"]["chamberLight"]["observedAt"])
        decoded = self.supervisor._lamp_observation(observed)
        self.assertIsNone(decoded["desiredState"])
        decoded = self.supervisor._lamp_observation(unknown, request_id=unknown["requestId"], mutation=True)
        self.assertIsNone(decoded["state"]); self.assertIsNone(decoded["observedAt"])
        self.assertTrue(decoded["inputAttempted"])
        for response, key, mutation in ((observed, "desiredState", False), (unknown, "state", True), (unknown, "observedAt", True)):
            malformed = json.loads(json.dumps(response)); malformed["result"]["chamberLight"].pop(key)
            with self.assertRaises(SupervisorError): self.supervisor._lamp_observation(malformed, mutation=mutation)


class ChamberLightProcessConfigTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve(); self.app = self.root / "Synthetic Studio.app"; self.app.mkdir()
        self.helper = self.root / "synthetic-worker"
        self.helper.write_text("#!/usr/bin/python3\nimport json,sys\nr=json.loads(sys.stdin.readline())\nprint(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:],request=r))))\n")
        self.helper.chmod(0o700); self.sha = hashlib.sha256(self.helper.read_bytes()).hexdigest()

    def test_worker_flag_default_off_and_cannot_enable_connect(self):
        process = WorkerProcess(self.helper, self.app, self.sha)
        self.assertFalse(process.lamp_control)
        self.assertNotIn("--lamp-control", process.request("inspectChamberLight")["result"]["argv"])
        with self.assertRaises(SupervisorError): process.request("setChamberLight")
        with self.assertRaises(SupervisorError): process.request("set_chamber_light")
        with self.assertRaises(SupervisorError): WorkerProcess(self.helper, self.app, self.sha, adapter="connect", lamp_control=True)
        with self.assertRaises(SupervisorError): WorkerProcess(self.helper, self.app, self.sha, lamp_control=1)
        process = WorkerProcess(self.helper, self.app, self.sha, lamp_control=True)
        reply = process.request("setChamberLight", fields={"printerId": "printer-a", "expectedPrinterLabel": "Synthetic H2C", "parameters": {"on": True}})
        self.assertEqual(reply["result"]["argv"], ["--application-path", str(self.app), "--lamp-control", "true"])
        self.assertEqual(reply["result"]["request"]["parameters"], {"on": True})

    def test_owner_config_secondary_application_and_boolean_are_strict(self):
        baseline = {"executable": str(self.helper), "application": str(self.app), "executable_sha256": self.sha,
                    "printer_id": "printer-a", "printer_label": "Synthetic H2C"}
        config = self.root / "config.json"
        def load(value):
            config.write_text(json.dumps(value)); config.chmod(0o600); return load_worker_config(config)
        self.assertNotIn("lamp_control_qualified", load(baseline))
        self.assertEqual(load({**baseline, "lamp_application": str(self.app), "lamp_control_qualified": True})["lamp_application"], str(self.app))
        for fields in ({"lamp_control_qualified": True}, {"lamp_application": str(self.app), "lamp_control_qualified": 1},
                       {"lamp_application": "relative.app"}, {"lamp_application": str(self.helper)}):
            with self.assertRaises(SupervisorError): load({**baseline, **fields})


if __name__ == "__main__":
    unittest.main()
