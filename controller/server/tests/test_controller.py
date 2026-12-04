import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import secrets
import ssl
import struct
import subprocess
import tempfile
import threading
import unittest
import uuid
import zipfile

from controller.server.archive import CHUNK, MAX_ARTIFACT, MAX_MEMBERS
from controller.server.http_server import ControllerHTTPServer
from controller.server.service import ControllerError, ControllerService, KINDS, create_config, load_config, utc
from controller.server.motion_runtime import MotionRuntime
from controller.server.report_stream import ReportFrameDecoder


def package(extra=(), compression=zipfile.ZIP_DEFLATED):
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w", compression=compression) as archive:
        archive.writestr("[Content_Types].xml", "<Types/>")
        archive.writestr("Metadata/plate_1.gcode", "; synthetic offline fixture\nG1 X1 Y1\n")
        for name, data in extra:
            archive.writestr(name, data)
    return output.getvalue()


class Clock:
    monotonic = 0
    wall_time = 1_800_000_000

    def tick(self, seconds):
        self.monotonic += seconds
        self.wall_time += seconds


class SyntheticAuthenticatedIdentityMonitor:
    """Real stream decoder and reducer, with a synthetic selected-printer bridge."""
    def __init__(self, service, clock, serial=None):
        self.service, self.clock = service, clock
        self.serial = serial or hashlib.sha256(b"SYNTHETIC12345").hexdigest()
        self.session, self.sequence = str(uuid.uuid4()), 0
        self.runtime = MotionRuntime(printer_id="synthetic-printer", verified_serial_sha256=self.serial,
            expected_printer_label="Offline test fixture", selection_generation=0, hardware_generation=0,
            wall=lambda: clock.wall_time, monotonic=lambda: clock.monotonic)
        self.runtime.model_restrictions = service.model_restrictions
        self.decoder = ReportFrameDecoder(self.serial, self.runtime.sink_factory,
            wall=lambda: clock.wall_time, monotonic=lambda: clock.monotonic, host_uptime=lambda: clock.monotonic)
        self.decoder.feed(self._frame("subscribed", 0))
        self.last_wall = clock.wall_time
    def _frame(self, kind, sequence, payload=b""):
        event = dict(schema_version=1, kind=kind, session_id=self.session, serial_sha256=self.serial,
                     sequence=sequence, received_at=self.clock.wall_time, received_monotonic=self.clock.monotonic)
        meta = json.dumps(event).encode(); body = struct.pack(">I", len(meta)) + meta + payload
        return struct.pack(">I", len(body)) + body
    def report(self, model="O1C2"):
        # A wall rollback retires the old verified stream. Simulate a fresh
        # authenticated subscription for unrelated pre-existing clock tests.
        if self.clock.wall_time < self.last_wall:
            self.decoder.close(); self.session, self.sequence = str(uuid.uuid4()), 0
            self.decoder = ReportFrameDecoder(self.serial, self.runtime.sink_factory,
                wall=lambda: self.clock.wall_time, monotonic=lambda: self.clock.monotonic,
                host_uptime=lambda: self.clock.monotonic)
            self.decoder.feed(self._frame("subscribed", 0))
        self.last_wall = self.clock.wall_time
        self.sequence += 1
        payload = json.dumps({"print": {"command":"push_status", "msg":0, "printer_type":model, "gcode_state":"IDLE"}}).encode()
        self.decoder.feed(self._frame("report", self.sequence, payload))
    def event(self, value):
        self.sequence += 1
        self.decoder.feed(self._frame("report", self.sequence, json.dumps(value).encode()))
    @property
    def has_current_full(self): return self.runtime.model_report_is_current()
    @property
    def printer(self):
        selected = (self.service.worker or {}).get("printer")
        return selected if ((selected or {}).get("identity") or {}).get("serial_sha256") == self.serial else None
    def model_status(self): return self.runtime.model_status()
    def close(self): self.decoder.close(); self.runtime.close()


class ControllerFixture:
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.clock = Clock()
        self.controller_id = str(uuid.uuid4())
        self.service = ControllerService(self.root / "state", self.controller_id,
                                         clock=lambda: self.clock.monotonic, wall=lambda: self.clock.wall_time,
                                         paired_client_id=str(uuid.uuid4()))
        self.addCleanup(lambda: self.service.close())
        self.identity_monitor = SyntheticAuthenticatedIdentityMonitor(self.service, self.clock)
        self.service._native_model_sink = self.identity_monitor
        self.addCleanup(self.identity_monitor.close)

    def ready(self, **updates):
        if self.identity_monitor.service is not self.service:
            self.identity_monitor.close()
            self.identity_monitor = SyntheticAuthenticatedIdentityMonitor(self.service, self.clock)
            self.service._native_model_sink = self.identity_monitor
            self.addCleanup(self.identity_monitor.close)
        printer = {"id": "synthetic-printer", "name": "Offline test fixture", "state": "idle",
                   "observed_at": utc(self.clock.wall_time), "cloud_connected": True, **updates}
        printer.setdefault("identity", {"schema_version": 1, "serial_sha256": self.identity_monitor.serial,
                                         "source": "connect_selected_device_ui"})
        self.identity_monitor.report()
        self.service.worker_update("synthetic-worker", {k: True for k in KINDS}, printer)

    def body(self, kind="jog", **updates):
        parameters = {"jog": {"axis": "x", "distance_mm": 1}, "refresh_status": {}, "home": {"axes": ["x", "y", "z"]}}.get(kind, {})
        body = {"id": str(uuid.uuid4()), "controller_id": self.controller_id,
                           "session_id": self.service.session_id, "kind": kind,
                           "printer_id": "synthetic-printer", "parameters": parameters, **updates}
        if kind == "print" and "print_review" not in updates:
            # Old safety regressions retain their purpose with an explicitly
            # synthetic qualified review; this never reads real hardware.
            from review_fixture import context
            body["parameters"] = {**body["parameters"], "project_revision": 71}
            if self.service.worker:
                binding = {"artifact_id": body["artifact_id"], "sha256": body["parameters"]["artifact_sha256"],
                           "byte_count": body["parameters"]["artifact_byte_count"], "plate_index": body["parameters"]["plate_index"],
                           "project_revision": body["parameters"]["project_revision"]}
                self.service.publish_print_review_context(self.service.worker["id"], context(body["printer_id"], self.clock.wall_time, binding))
            review = self.service.issue_print_review(json.dumps({"schema_version": 1,
                **{key: body[key] for key in ("controller_id", "session_id", "printer_id", "artifact_id", "parameters")}}).encode())
            body["print_review"] = {"schema_version": 1, "review_id": review["review_id"], "review_sha256": review["review_sha256"]}
        return json.dumps(body).encode()

    def assertCode(self, code, action):
        with self.assertRaises(ControllerError) as error:
            action()
        self.assertEqual(error.exception.code, code)

    def upload(self, payload=None, artifact_id=None):
        payload = payload if payload is not None else package()
        return self.service.upload(artifact_id or str(uuid.uuid4()), hashlib.sha256(payload).hexdigest(), len(payload), io.BytesIO(payload))

class ServiceTests(ControllerFixture, unittest.TestCase):
    def test_expired_authenticated_state_cannot_be_refreshed_by_worker_or_unrelated_reports(self):
        self.ready()
        self.assertIsNone(self.service.model_write_block(self.identity_monitor.serial))
        self.clock.tick(31)
        printer = dict(self.service.worker["printer"])
        printer["observed_at"] = utc(self.clock.wall_time)
        self.service.worker_update("synthetic-worker", {k: True for k in KINDS}, printer)
        self.assertIsNotNone(self.service.model_write_block(self.identity_monitor.serial))
        self.identity_monitor.event({"print": {"command": "push_status", "msg": 1, "bed_temper": 25}})
        self.identity_monitor.event({"info": {"command": "get_version", "module": [{"name": "ota", "product_name": "Bambu Lab H2C"}]}})
        self.assertIsNotNone(self.service.model_write_block(self.identity_monitor.serial))
        self.identity_monitor.close()
        self.assertIsNotNone(self.service.model_write_block(self.identity_monitor.serial))

    def test_fixture_handles_explicitly_absent_worker_identity(self):
        self.ready()
        self.service.worker["printer"]["identity"] = None
        self.assertIsNone(self.identity_monitor.printer)
        self.assertIsNotNone(self.service.model_write_block(self.identity_monitor.serial))

    def test_synthetic_authenticated_model_fixture_still_denies_unknown_and_wrong_serial(self):
        self.ready()
        self.assertIsNone(self.service.model_write_block(self.identity_monitor.serial))
        self.identity_monitor.report(model="FUTURE")
        self.assertIsNotNone(self.service.model_write_block(self.identity_monitor.serial))
        self.identity_monitor.report(model="O1C2")
        self.assertIsNone(self.service.model_write_block(self.identity_monitor.serial))
        self.assertIsNotNone(self.service.model_write_block("b" * 64))
        self.identity_monitor.close()
        self.assertIsNotNone(self.service.model_write_block(self.identity_monitor.serial))


    def test_all_actions_unavailable_without_real_worker(self):
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertCode("capability_unavailable", lambda: self.service.submit(self.body()))
        self.assertIsNone(self.service.claim_next("synthetic-worker"))

    def test_exact_body_idempotency_and_conflict(self):
        self.ready()
        raw = self.body()
        first, created = self.service.submit(raw)
        second, repeated = self.service.submit(raw)
        self.assertTrue(created)
        self.assertFalse(repeated)
        self.assertEqual(first, second)
        self.assertCode("idempotency_conflict", lambda: self.service.submit(raw + b" "))

    def test_worker_transitions_need_claim_running_and_evidence(self):
        self.ready()
        job, _ = self.service.submit(self.body())
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["state"], "awaiting_execution")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertCode("invalid_transition", lambda: self.service.complete(job["id"], claim["claim_token"], "succeeded", {"evidence": "ui_action_confirmed"}))
        self.service.mark_running(job["id"], claim["claim_token"])
        self.assertCode("evidence_required", lambda: self.service.complete(job["id"], claim["claim_token"], "succeeded"))
        self.service.complete(job["id"], claim["claim_token"], "succeeded", {"evidence": "ui_action_confirmed"})
        self.assertEqual(self.service.get_job(job["id"])["result"]["evidence"], "ui_action_confirmed")
        self.assertCode("stale_worker_claim", lambda: self.service.mark_running(job["id"], claim["claim_token"]))

    def test_restart_uncertainty_and_no_queued_replay(self):
        self.ready()
        raw = self.body()
        running, _ = self.service.submit(raw)
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(running["id"], claim["claim_token"])
        queued, _ = self.service.submit(self.body())
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id)
        self.assertEqual(self.service.get_job(running["id"])["state"], "uncertain")
        self.assertEqual(self.service.get_job(queued["id"])["state"], "failed")
        self.assertEqual(self.service.submit(raw)[0]["state"], "uncertain")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))

    def test_claim_timeout_uncertainty_no_late_success(self):
        self.ready()
        job, _ = self.service.submit(self.body())
        claim = self.service.claim_next("synthetic-worker")
        self.clock.tick(121)
        self.assertCode("stale_worker_claim", lambda: self.service.complete(job["id"], claim["claim_token"], "failed"))
        # A rejected operation must not roll back the only expiry observation.
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")

    def test_queue_expiry_uses_monotonic_even_after_failed_request(self):
        self.ready()
        job, _ = self.service.submit(self.body())
        self.clock.wall_time -= 100_000
        self.clock.monotonic += 301
        self.assertCode("capability_unavailable", lambda: self.service.submit(self.body()))
        self.assertEqual(self.service.get_job(job["id"])["error"]["code"], "queue_expired")

    def test_stale_selection_session_worker_and_cloud_are_rejected(self):
        self.ready()
        self.assertCode("stale_controller_session", lambda: self.service.submit(self.body(session_id=str(uuid.uuid4()))))
        self.assertCode("stale_printer_selection", lambda: self.service.submit(self.body(printer_id="other")))
        self.ready(cloud_connected=False)
        self.assertCode("cloud_state_unverified", lambda: self.service.submit(self.body()))
        self.ready(state="printing")
        self.assertCode("printer_not_idle", lambda: self.service.submit(self.body()))
        self.clock.tick(16)
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertCode("capability_unavailable", lambda: self.service.submit(self.body()))

    def test_artifact_digest_immutable_storage_and_duplicate(self):
        payload = package()
        artifact, created = self.upload(payload)
        self.assertTrue(created)
        files = list(self.service.artifacts.glob("*.3mf"))
        self.assertEqual(len(files), 1)
        self.assertEqual(files[0].read_bytes(), payload)
        self.assertEqual(files[0].stat().st_mode & 0o777, 0o400)
        self.assertTrue(files[0].name.startswith(artifact["sha256"]))
        self.assertFalse(self.upload(payload, artifact["artifact_id"])[1])
        self.assertEqual(len(list(self.service.artifacts.glob("*.3mf"))), 1)
        self.assertCode("artifact_id_conflict", lambda: self.upload(package([("Metadata/x.json", "{}")] ), artifact["artifact_id"]))

    def test_artifact_linked_before_ledger_commit_is_verified_then_recovered(self):
        payload = package()
        artifact_id = str(uuid.uuid4())
        digest = hashlib.sha256(payload).hexdigest()
        target = self.service.artifacts / (digest + "-" + artifact_id + ".3mf")
        target.write_bytes(payload)
        os.chmod(target, 0o400)
        orphan = self.service.artifacts / (".incoming-" + str(uuid.uuid4()))
        os.link(target, orphan)
        inode = target.stat().st_ino
        result, created = self.upload(payload, artifact_id)
        self.assertTrue(created)
        self.assertEqual(result["sha256"], digest)
        self.assertEqual(target.stat().st_ino, inode)
        self.assertFalse(orphan.exists())
        self.assertEqual(target.stat().st_nlink, 1)

    def test_target_change_invalidates_queued_and_claimed_work(self):
        self.ready()
        first, _ = self.service.submit(self.body())
        claim = self.service.claim_next("synthetic-worker")
        second, _ = self.service.submit(self.body())
        self.ready(id="different-selected-printer")
        self.assertEqual(self.service.get_job(first["id"])["state"], "uncertain")
        self.assertEqual(self.service.get_job(second["id"])["state"], "failed")
        self.assertCode("stale_worker_claim", lambda: self.service.mark_running(first["id"], claim["claim_token"]))

    def test_orphan_with_wrong_bytes_is_not_overwritten(self):
        payload = package()
        artifact_id = str(uuid.uuid4())
        target = self.service.artifacts / (hashlib.sha256(payload).hexdigest() + "-" + artifact_id + ".3mf")
        target.write_bytes(b"x" * len(payload))
        os.chmod(target, 0o400)
        self.assertCode("artifact_storage_conflict", lambda: self.upload(payload, artifact_id))
        self.assertEqual(target.read_bytes(), b"x" * len(payload))

    def test_wrong_digest_short_body_and_size_limit_cleanup(self):
        payload = package()
        self.assertCode("artifact_digest_mismatch", lambda: self.service.upload(str(uuid.uuid4()), "0" * 64, len(payload), io.BytesIO(payload)))
        self.assertCode("incomplete_upload", lambda: self.service.upload(str(uuid.uuid4()), hashlib.sha256(payload).hexdigest(), len(payload), io.BytesIO(payload[:-1])))
        self.assertCode("artifact_size_limit", lambda: self.service.upload(str(uuid.uuid4()), "0" * 64, MAX_ARTIFACT + 1, io.BytesIO()))
        self.assertEqual(list(self.service.artifacts.iterdir()), [])

    def test_streaming_reads_are_bounded(self):
        payload = package([("Metadata/plate_2.gcode", secrets.token_bytes(CHUNK * 3))])
        class Bounded(io.BytesIO):
            def read(self, count=-1):
                if not 0 <= count <= CHUNK:
                    raise AssertionError("Unbounded read")
                return super().read(count)
        self.service.upload(str(uuid.uuid4()), hashlib.sha256(payload).hexdigest(), len(payload), Bounded(payload))

    def test_print_binds_uploaded_digest_count_and_plate(self):
        self.ready()
        artifact, _ = self.upload()
        params = {"plate_index": 1, "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]}
        job, _ = self.service.submit(self.body("print", artifact_id=artifact["artifact_id"], parameters=params))
        self.assertEqual(job["artifact_id"], artifact["artifact_id"])
        params["plate_index"] = 2
        self.assertCode("artifact_binding_mismatch", lambda: self.service.submit(self.body("print", artifact_id=artifact["artifact_id"], parameters=params)))

    def test_archive_traversal_duplicate_symlink_bomb_and_member_count(self):
        symlink = zipfile.ZipInfo("Metadata/link.gcode")
        symlink.create_system = 3
        symlink.external_attr = 0o120777 << 16
        cases = [[("Metadata/../escape.gcode", "bad")], [("Metadata\\escape.gcode", "bad")],
                 [("Metadata/PLATE_1.gcode", "bad")], [(symlink, "target")],
                 [("Metadata/bomb.gcode", b"0" * (1 << 20))],
                 [(f"Metadata/m{i}.json", "{}") for i in range(MAX_MEMBERS)]]
        for extra in cases:
            with self.subTest(entries=len(extra)):
                self.assertCode("invalid_print_archive", lambda: self.upload(package(extra)))
        self.assertCode("invalid_print_archive", lambda: self.upload(package() + b"trailing"))

    def test_canonical_plate_md5_matches_streamed_gcode(self):
        gcode = b"; synthetic offline fixture\nG1 X1 Y1\n"
        checksum = hashlib.md5(gcode).hexdigest()
        for value in (checksum, checksum.upper()):
            self.assertTrue(self.upload(package([("Metadata/plate_1.gcode.md5", value)]))[1])
        # Sidecars may occur before their G-code in native ZIP entry order.
        second_gcode = secrets.token_bytes(CHUNK * 3 + 1)
        second_checksum = hashlib.md5(second_gcode).hexdigest().upper()
        self.assertTrue(self.upload(package([("Metadata/plate_64.gcode.md5", second_checksum),
                                            ("Metadata/plate_64.gcode", second_gcode)]))[1])

    def test_md5_sidecar_is_narrow_not_a_generic_extension(self):
        valid = hashlib.md5(b"; synthetic offline fixture\nG1 X1 Y1\n").hexdigest()
        for name in ("Metadata/other.md5", "Metadata/plate_0.gcode.md5", "Metadata/plate_65.gcode.md5",
                     "Metadata/plate_01.gcode.md5", "Metadata/nested/plate_1.gcode.md5", "3D/plate_1.gcode.md5",
                     "Metadata/plate_1.gcode.MD5"):
            with self.subTest(name=name):
                self.assertCode("invalid_print_archive", lambda: self.upload(package([(name, valid)])))

    def test_malformed_mismatched_or_orphan_md5_sidecar_rejected(self):
        valid = hashlib.md5(b"; synthetic offline fixture\nG1 X1 Y1\n").hexdigest()
        for data in (valid + "\n", valid[:-1], "x" * 32, "0" * 32, b"\xff" * 32):
            self.assertCode("invalid_print_archive", lambda: self.upload(package([("Metadata/plate_1.gcode.md5", data)])))
        self.assertCode("invalid_print_archive", lambda: self.upload(package([("Metadata/plate_2.gcode.md5", valid)])))
        self.assertCode("invalid_print_archive", lambda: self.upload(package([("Metadata/plate_2.gcode", b""),
            ("Metadata/plate_2.gcode.md5", hashlib.md5(b"").hexdigest())])))

    def test_config_private_token_persistent_and_permissions_rejected(self):
        path = self.root / "private" / "config.json"
        config = create_config(path)
        self.assertEqual(config, load_config(path))
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(len(config["bearer_token"]), 43)
        os.chmod(path, 0o644)
        self.assertCode("private_config_required", lambda: load_config(path))

    def test_second_service_cannot_recover_active_ledger(self):
        self.assertCode("controller_already_running", lambda: ControllerService(self.root / "state", self.controller_id))


class HTTPTests(ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.cert, self.key = self.root / "cert.pem", self.root / "key.pem"
        config = self.root / "openssl.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", str(config),
                        "-keyout", str(self.key), "-out", str(self.cert)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        self.token = secrets.token_urlsafe(32)
        self.server = ControllerHTTPServer(("127.0.0.1", 0), self.service, self.token, self.cert, self.key)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop)
        self.context = ssl.create_default_context(cafile=str(self.cert))

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)

    def request(self, method, path, body=None, headers=None, token=True, context=None):
        connection = http.client.HTTPSConnection("127.0.0.1", self.server.server_port, context=context or self.context, timeout=3)
        values = {"Authorization": "Bearer " + self.token} if token else {}
        values.update(headers or {})
        connection.request(method, path, body=body, headers=values)
        response = connection.getresponse()
        result = (response.status, json.loads(response.read()))
        connection.close()
        return result

    def test_authentication_health_and_private_error(self):
        status, body = self.request("GET", "/v1/health", token=False)
        self.assertEqual(status, 401)
        self.assertNotIn(self.token, json.dumps(body))
        self.assertEqual(self.request("GET", "/v1/health")[0], 200)
        self.assertEqual(self.request("GET", "/v1/status")[1]["printer"], None)

    def test_mobile_readers_have_independent_volatile_presence(self):
        def headers(role):
            return {"X-Polyform-Device-Class": role, "X-Polyform-Mobile-Session": str(uuid.uuid4())}
        def states():
            status, body = self.request("GET", "/v1/status")
            self.assertEqual(status, 200)
            snapshot = body["mobile_connections"]
            self.assertEqual(snapshot, self.server.mobile_connections.snapshot())
            self.assertEqual(snapshot["schema_version"], 1)
            self.assertEqual(snapshot["expires_after_seconds"], 30)
            return tuple(snapshot[role]["state"] for role in ("ipad", "iphone"))
        pad, phone = headers("ipad"), headers("iphone")
        self.assertEqual(states(), ("unreported", "unreported"))
        self.assertEqual(self.request("GET", "/v1/health", headers=pad)[0], 200)
        self.assertEqual(states(), ("connected", "unreported"))
        self.clock.tick(12)
        code, body = self.request("GET", "/v1/status", headers=phone)
        self.assertEqual(code, 200)
        self.assertEqual(body["mobile_connections"]["ipad"]["state"], "connected")
        self.assertEqual(body["mobile_connections"]["iphone"]["state"], "connected")
        self.assertNotIn(phone["X-Polyform-Mobile-Session"], json.dumps(body))
        self.clock.tick(18)
        self.assertEqual(states(), ("not_connected", "connected"))
        another_pad = headers("ipad")
        self.assertEqual(self.request("GET", "/v1/status", headers=another_pad)[0], 200)
        self.clock.tick(12)
        self.assertEqual(states(), ("connected", "not_connected"))
        self.clock.tick(30)
        self.assertEqual(states(), ("not_connected", "not_connected"))

    def test_mobile_presence_requires_valid_metadata_on_successful_authenticated_reads(self):
        valid = {"X-Polyform-Device-Class": "ipad", "X-Polyform-Mobile-Session": str(uuid.uuid4())}
        self.assertEqual(self.request("GET", "/v1/health", headers=valid, token=False)[0], 401)
        self.assertEqual(self.request("GET", "/v1/contracts/print-review", headers=valid)[0], 200)
        for metadata in ({}, {"User-Agent": "iPad"}, {**valid, "X-Polyform-Device-Class": "mac"},
                         {**valid, "X-Polyform-Mobile-Session": "invalid"},
                         {**valid, "X-Polyform-Mobile-Session": valid["X-Polyform-Mobile-Session"].upper()},
                         {"X-Polyform-Device-Class": "ipad"}):
            self.assertEqual(self.request("GET", "/v1/status", headers=metadata)[0], 200)
        self.assertEqual(self.server.mobile_connections.snapshot()["ipad"]["state"], "unreported")
        self.assertEqual(self.server.mobile_connections.snapshot()["iphone"]["state"], "unreported")

    def test_fast_same_endpoint_restart_after_authenticated_close(self):
        port = self.server.server_port
        for _ in range(3):
            status, body = self.request("GET", "/v1/health")
            self.assertEqual(status, 200)
            self.assertEqual(body["controller_id"], self.controller_id)
            self.stop()
            replacement = ControllerHTTPServer(("127.0.0.1", port), self.service, self.token, self.cert, self.key)
            self.server = replacement
            self.thread = threading.Thread(target=replacement.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
            self.thread.start()
        self.assertEqual(self.request("GET", "/v1/health")[0], 200)

    def test_active_listener_cannot_be_shared_by_another_server(self):
        with self.assertRaises(OSError):
            other = ControllerHTTPServer(("127.0.0.1", self.server.server_port), self.service, self.token, self.cert, self.key)
            other.server_close()
        self.assertEqual(self.request("GET", "/v1/health")[0], 200)

    def test_tls_untrusted_certificate_is_rejected(self):
        with self.assertRaises(ssl.SSLCertVerificationError):
            self.request("GET", "/v1/health", context=ssl.create_default_context())

    def test_lengths_transfer_encoding_and_duplicate_ids(self):
        self.assertEqual(self.request("POST", "/v1/jobs", b"", {"Content-Length": "65537", "Content-Type": "application/json"})[0], 413)
        self.assertEqual(self.request("POST", "/v1/jobs", b"", {"Transfer-Encoding": "chunked", "Content-Type": "application/json"})[0], 400)
        self.ready()
        raw = self.body()
        self.assertEqual(self.request("POST", "/v1/jobs", raw, {"Content-Type": "application/json"})[0], 201)
        self.assertEqual(self.request("POST", "/v1/jobs", raw, {"Content-Type": "application/json"})[0], 200)
        self.assertEqual(self.request("POST", "/v1/jobs", raw + b" ", {"Content-Type": "application/json"})[0], 409)

    def test_https_artifact_and_job_roundtrip(self):
        self.ready()
        payload = package()
        artifact_id = str(uuid.uuid4())
        headers = {"Content-Type": "application/octet-stream", "X-Artifact-SHA256": hashlib.sha256(payload).hexdigest()}
        status, artifact = self.request("PUT", "/v1/artifacts/" + artifact_id, payload, headers)
        self.assertEqual(status, 201)
        raw = self.body("print", artifact_id=artifact_id, parameters={"plate_index": 1, "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]})
        status, receipt = self.request("POST", "/v1/jobs", raw, {"Content-Type": "application/json"})
        self.assertEqual(status, 201)
        self.assertEqual(self.request("GET", "/v1/jobs/" + receipt["job"]["id"])[1], receipt)


if __name__ == "__main__":
    unittest.main()
