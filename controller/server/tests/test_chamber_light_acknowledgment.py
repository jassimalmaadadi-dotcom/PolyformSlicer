"""Synthetic lamp-only acknowledgment; no helper input or physical resolution."""
import copy
import http.client
import json
import secrets
import ssl
import subprocess
import threading
import unittest
import uuid
from unittest import mock

from controller.server.http_server import ControllerHTTPServer
from controller.server.service import ControllerError, ControllerService, KINDS, utc
from controller.server.tests import test_chamber_light as fixtures


class AcknowledgmentFixture:
    make_supervisor = fixtures.ChamberLightTests.make_supervisor
    publish_primary = fixtures.ChamberLightTests.publish_primary
    body = fixtures.ChamberLightTests.body
    create = fixtures.ChamberLightTests.create
    sets = fixtures.ChamberLightTests.sets

    def setUp(self):
        fixtures.ChamberLightTests.setUp(self)
        self.original_body = self.body()
        self.create(self.original_body)
        self.lamp.unknown = True
        self.original = self.supervisor.run_next()
        self.assertEqual(self.original["state"], "uncertain")
        self.lamp.unknown = False
        self.read_count = 0
        self.read_changes = {}
        self.read_hook = None
        original_request = self.lamp.request

        def request(command, **arguments):
            response = original_request(command, **arguments)
            if command == "inspectChamberLight":
                self.read_count += 1
                response["result"]["chamberLight"].update(self.read_changes)
                if self.read_hook is not None:
                    self.read_hook(response)
            return response

        self.lamp.request = request

    def ack_body(self, **changes):
        return {"controller_id": self.controller_id, "session_id": self.service.session_id,
                "printer_id": "printer-a", **changes}

    def ack(self, **changes):
        return self.supervisor.acknowledge_chamber_light(self.original["id"], json.dumps(self.ack_body(**changes)).encode())

    def assert_immutable_job(self, response):
        current = copy.deepcopy(response["job"])
        acknowledgment = current.pop("lamp_acknowledgment")
        self.assertEqual(current, self.original)
        self.assertEqual(set(acknowledgment), {"schema_version", "job_id", "printer_id", "controller_id", "session_id",
            "acknowledged_at", "state", "observed_at", "process_id", "window_id", "source", "prior_outcome"})
        self.assertEqual(acknowledgment["job_id"], self.original["id"])
        self.assertEqual(acknowledgment["prior_outcome"], "unknown")
        self.assertEqual(acknowledgment["source"], "studio_reported_state")


class ChamberLightAcknowledgmentTests(AcknowledgmentFixture, unittest.TestCase):
    def test_ack_preserves_uncertain_result_and_permits_only_new_lamp_uuid(self):
        with self.assertRaises(ControllerError):
            self.create(self.body())
        response = self.ack()
        self.assertEqual(set(response), {"job", "chamber_light"})
        self.assert_immutable_job(response)
        self.assertEqual(response["job"]["lamp_acknowledgment"]["state"], "off")
        current = dict(self.service.status()["chamber_light"]); current.pop("name", None)
        self.assertEqual(response["chamber_light"], current)
        self.assertNotIn("name", response["chamber_light"])
        self.assertEqual(self.read_count, 2)
        self.assertEqual(len(self.sets()), 1)
        self.assertEqual(self.primary.calls, [])
        duplicate, created = self.create(self.original_body)
        self.assertFalse(created)
        self.assertEqual(duplicate, response["job"])
        self.assertIsNone(self.supervisor.run_next())
        self.assertTrue(self.create(self.body())[1])
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_lost_ack_reply_replays_exact_original_proof_without_new_read_or_renewal(self):
        raw = json.dumps(self.ack_body()).encode()
        first = self.supervisor.acknowledge_chamber_light(self.original["id"], raw)
        self.clock += 100
        self.wall += 100
        self.lamp.read_failure = True
        before = list(self.lamp.calls)
        again = self.supervisor.acknowledge_chamber_light(self.original["id"], raw)
        self.assertEqual(first, again)
        self.assertEqual(self.lamp.calls, before)
        self.assertIsNone(self.service.status()["chamber_light"])
        self.assertEqual(self.service.db.execute("SELECT COUNT(*) FROM job_chamber_light_acknowledgments").fetchone()[0], 1)

    def test_restart_get_recovers_ack_without_session_but_ack_cannot_replace_it(self):
        first = self.ack()
        old_raw = json.dumps(self.ack_body()).encode()
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, clock=lambda: self.clock, wall=lambda: self.wall)
        self.supervisor = self.make_supervisor()
        self.publish_primary()
        self.assertEqual(self.service.get_job(self.original["id"]), first["job"])
        for raw in (old_raw, json.dumps(self.ack_body()).encode()):
            with self.assertRaises(ControllerError) as error:
                self.supervisor.acknowledge_chamber_light(self.original["id"], raw)
            self.assertEqual(error.exception.code, "stale_controller_session")
        self.assertEqual(self.read_count, 2)
        self.assertEqual(self.service.get_job(self.original["id"]), first["job"])

    def test_uncertain_job_after_restart_uses_current_process_not_original_dispatch(self):
        old_session = self.service.session_id
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, clock=lambda: self.clock, wall=lambda: self.wall)
        self.supervisor = self.make_supervisor()
        self.publish_primary(printer=False)
        self.read_changes = {"processID": 701, "windowID": 45}
        with self.assertRaises(ControllerError):
            self.ack(session_id=old_session)
        response = self.ack()
        self.assert_immutable_job(response)
        self.assertEqual(response["job"]["lamp_acknowledgment"]["process_id"], 701)
        self.assertEqual(response["job"]["lamp_acknowledgment"]["window_id"], 45)
        original_binding = json.loads(self.service.db.execute("SELECT binding FROM job_chamber_light WHERE job=?", (self.original["id"],)).fetchone()[0])
        self.assertEqual(original_binding["process_id"], 700)
        self.assertTrue(self.create(self.body())[1])

    def test_only_uncertain_lamp_exact_target_and_current_session_can_acknowledge(self):
        for changes in ({"extra": True}, {"controller_id": str(uuid.uuid4())}, {"session_id": str(uuid.uuid4())},
                        {"printer_id": "other"}, {"printer_id": None}, {"controller_id": True}):
            with self.subTest(changes=changes), self.assertRaises(ControllerError):
                self.ack(**changes)
        for state in ("accepted", "awaiting_execution", "running", "succeeded", "failed"):
            self.service.db.execute("UPDATE jobs SET state=? WHERE id=?", (state, self.original["id"]))
            with self.subTest(state=state), self.assertRaises(ControllerError):
                self.ack()
        self.service.db.execute("UPDATE jobs SET state='uncertain',kind='prepare_print' WHERE id=?", (self.original["id"],))
        with self.assertRaises(ControllerError) as error:
            self.ack()
        self.assertEqual(error.exception.code, "chamber_light_acknowledgment_not_supported")
        self.assertEqual(self.read_count, 0)
        self.assertEqual(self.service.db.execute("SELECT COUNT(*) FROM job_chamber_light_acknowledgments").fetchone()[0], 0)

    def test_current_worker_target_and_secondary_qualification_remain_required(self):
        self.supervisor.lamp_control_qualified = False
        with self.assertRaises(ControllerError):
            self.ack()
        self.supervisor.lamp_control_qualified = True
        self.publish_primary(target="other")
        with self.assertRaises(ControllerError):
            self.ack()
        self.publish_primary()
        self.clock += 16
        self.wall += 16
        with self.assertRaises(ControllerError):
            self.ack()
        self.assertEqual(self.read_count, 0)

    def test_changed_process_window_state_and_stale_or_partial_read_never_acknowledge(self):
        cases = ({"processID": 701}, {"windowID": 45}, {"state": "on", "initialState": "on"},
                 {"observedAt": utc(self.wall - 16)}, {"selectedPrinterLabelVerified": False},
                 {"onlineVerified": False}, {"state": None, "observedAt": None}, {"inputAttempted": True})
        for changes in cases:
            with self.subTest(changes=changes):
                self.read_count = 0
                self.read_hook = lambda response, changes=changes: response["result"]["chamberLight"].update(changes) if self.read_count == 2 else None
                with self.assertRaises(ControllerError):
                    self.ack()
                self.assertNotIn("lamp_acknowledgment", self.service.get_job(self.original["id"]))
                self.assertIsNone(self.service.status()["chamber_light"])
        self.assertEqual(len(self.sets()), 1)

    def test_cancellation_and_context_change_during_read_do_not_publish_ack(self):
        for context in ("cancel", "target", "worker", "clock", "source_age"):
            with self.subTest(context=context):
                self.publish_primary()
                self.supervisor.cancel = threading.Event()
                self.read_count = 0
                def mutate(response):
                    if self.read_count != 2:
                        return
                    if context == "cancel": self.supervisor.cancel.set()
                    elif context == "target": self.publish_primary(target="other")
                    elif context == "worker": self.service.worker_update("other-worker", {k: False for k in KINDS}, None)
                    elif context == "clock": self.clock -= 1
                    else:
                        self.clock += 15; self.wall += 15
                        response["result"]["chamberLight"]["observedAt"] = utc(self.wall - 15)
                self.read_hook = mutate
                with self.assertRaises(ControllerError):
                    self.ack()
                self.assertNotIn("lamp_acknowledgment", self.service.get_job(self.original["id"]))
        self.assertEqual(len(self.sets()), 1)

    def test_cancelled_or_busy_lock_is_bounded_and_has_no_helper_read(self):
        self.supervisor.cancel = threading.Event()
        self.supervisor.cancel.set()
        with self.assertRaises(ControllerError) as error:
            self.ack()
        self.assertEqual(error.exception.code, "chamber_light_acknowledgment_cancelled")
        self.supervisor.cancel.clear()
        with mock.patch("controller.server.supervisor.time.monotonic", side_effect=[10, 16]):
            with self.assertRaises(ControllerError) as error:
                self.ack()
        self.assertEqual(error.exception.code, "chamber_light_acknowledgment_busy")
        self.assertTrue(self.supervisor.operation_lock.acquire(blocking=False))
        self.supervisor.operation_lock.release()
        self.assertEqual(self.read_count, 0)

    def test_ack_does_not_relax_other_lamp_unknown_or_print_and_preparation_fences(self):
        for kind in ("print", "prepare_print", "set_chamber_light"):
            other = str(uuid.uuid4())
            self.service.db.execute("INSERT INTO jobs(id,body_sha,kind,printer,parameters,state,created,expires,updated) VALUES(?,?,?,?,?,?,?,?,?)",
                (other, "a" * 64, kind, "printer-a", "{}", "uncertain", self.wall, self.wall + 300, self.wall))
        self.ack()
        with self.assertRaises(ControllerError) as error:
            self.create(self.body())
        self.assertEqual(error.exception.code, "chamber_light_action_unresolved")
        self.service.worker_update(self.supervisor.worker_id, {k: True for k in KINDS},
            {"id": "printer-a", "name": "Synthetic H2C", "state": "idle", "observed_at": utc(self.wall), "cloud_connected": True})
        home = self.body(); home["kind"] = "home"; home["parameters"] = {"axes": ["x", "y", "z"]}
        with self.assertRaises(ControllerError) as error:
            self.create(home)
        self.assertEqual(error.exception.code, "printer_action_unresolved")
        self.assertEqual(self.service.db.execute("SELECT COUNT(*) FROM jobs WHERE state='uncertain'").fetchone()[0], 4)
        self.assertTrue(self.service.startup_navigation_blocked())


class ChamberLightAcknowledgmentHTTPTests(AcknowledgmentFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        cert, key = self.root / "cert.pem", self.root / "key.pem"
        config = self.root / "openssl.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", str(config),
            "-keyout", str(key), "-out", str(cert)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.token = secrets.token_urlsafe(32)
        self.server = ControllerHTTPServer(("127.0.0.1", 0), self.service, self.token, cert, key,
            acknowledge_chamber_light=self.supervisor.acknowledge_chamber_light)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop_server)
        self.context = ssl.create_default_context(cafile=str(cert))

    def stop_server(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)

    def request(self, method, path, body=None, *, authenticated=True):
        connection = http.client.HTTPSConnection("127.0.0.1", self.server.server_port, context=self.context, timeout=5)
        headers = {"Content-Type": "application/json"}
        if authenticated:
            headers["Authorization"] = "Bearer " + self.token
        connection.request(method, path, body=json.dumps(body).encode() if body is not None else None, headers=headers)
        response = connection.getresponse()
        value, status = json.loads(response.read()), response.status
        connection.close()
        return status, value

    def test_real_tls_ack_flat_response_exact_replay_get_and_no_second_input(self):
        path = "/v1/jobs/" + self.original["id"]
        status, first = self.request("POST", path + "/chamber-light-acknowledgment", self.ack_body())
        self.assertEqual(status, 200)
        self.assert_immutable_job(first)
        self.assertEqual(self.request("GET", path), (200, {"job": first["job"]}))
        self.assertEqual(self.request("POST", path + "/chamber-light-acknowledgment", self.ack_body()), (200, first))
        self.assertEqual(self.read_count, 2)
        self.assertEqual(len(self.sets()), 1)
        status, body = self.request("POST", "/v1/jobs", self.body())
        self.assertEqual(status, 201)
        self.assertEqual(body["job"]["kind"], "set_chamber_light")
        self.assertNotIn("lamp_acknowledgment", body["job"])

    def test_real_tls_boundary_does_not_admit_arbitrary_proof_or_disabled_route(self):
        path = "/v1/jobs/" + self.original["id"] + "/chamber-light-acknowledgment"
        self.assertEqual(self.request("POST", path, self.ack_body(), authenticated=False)[0], 401)
        self.assertEqual(self.request("POST", path, self.ack_body(state="off"))[0], 409)
        self.server.acknowledge_chamber_light = None
        status, body = self.request("POST", path, self.ack_body())
        self.assertEqual(status, 409)
        self.assertEqual(body["error"]["code"], "capability_unavailable")
        self.assertEqual(self.read_count, 0)
        self.assertNotIn("lamp_acknowledgment", self.service.get_job(self.original["id"]))
