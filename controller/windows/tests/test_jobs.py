"""Synthetic HTTP journeys through the actual durable printer ledgers."""
import contextlib
import email.message
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

from controller.server.http_server import ControllerHandler
from controller.server.lan_print import LARGE_TRANSFER_HELPER_VERSION, LanPrintJobs
from controller.server.printer_storage import PrinterStorageOperations
from controller.server.service import ControllerError, ControllerService
from controller.windows import jobs
from controller.windows.state import WindowsControllerService


SELECTED = {"name": "Fixture", "host": "192.168.0.18", "serial": "SYNTHETIC0123", "access_code": "test-only"}
SERIAL_HASH = hashlib.sha256(SELECTED["serial"].encode()).hexdigest()


class MemoryLink:
    generation = 7

    def __init__(self):
        self.sent = []
        self.active = False
        self.listener = self.storage_listener = None

    def start(self):
        self.assert_listeners_present()
        self.active = True

    def assert_listeners_present(self):
        assert self.listener is not None and self.storage_listener is not None

    def shutdown(self):
        self.assert_listeners_present()
        self.active = False
        self.listener.helper_stopped(self.generation)
        self.storage_listener.helper_stopped(self.generation)

    def snapshot(self):
        return {"version": LARGE_TRANSFER_HELPER_VERSION}

    def helper_state(self):
        return "ready" if self.active else "unavailable"

    def ready_generation(self):
        return self.generation if self.active else None

    def send(self, command, *, generation):
        if generation != self.ready_generation():
            return False
        if command["cmd"] == "send":
            row = self.listener.db.execute(
                "SELECT state, go_issued FROM lan_print_jobs WHERE job_id=?", (command["job_id"],)
            ).fetchone()
            assert tuple(row) == ("sending", 1)
        self.sent.append(command)
        return True


class FixturePrinter:
    def __init__(self, *, drop_reply=False):
        self.drop_reply = drop_reply
        self.frames = []
        self.reports = []
        self.files = {"/fixture.3mf": b"stored sample"}
        self.port = 0

    @contextlib.contextmanager
    def mqtt_session(self, printer, anchors):
        yield self

    def getpeercert(self, *, binary_form):
        return b"fixture certificate"

    def trust_context(self, anchors):
        return None, None

    def request_status(self, client, serial, sequence):
        state = "RUNNING" if self.frames and not self.drop_reply else "IDLE"
        report = dict(command="push_status", msg=0, gcode_state=state,
                      ams={"ams": [{"id": "0", "tray": [{"id": "0", "tray_type": "PLA"}]}]})
        if self.frames:
            report["gcode_file"] = self.frames[-1]["file"]
        self.reports.append(report)

    def receive_report(self, client, serial, *, timeout):
        if not self.reports:
            raise TimeoutError()
        return json.dumps({"print": self.reports.pop(0)}).encode()

    @staticmethod
    def wire_string(value):
        return b""

    @staticmethod
    def packet(header, body):
        return body

    @staticmethod
    def canonical(value):
        return json.dumps(value).encode()

    def sendall(self, frame):
        payload = json.loads(frame)["print"]
        self.frames.append(payload)
        if not self.drop_reply:
            self.reports.append(dict(command="project_file", sequence_id=payload["sequence_id"], result="success"))

    def ftp(self, *args, **kwargs):
        return FixtureFTP(self.files)


class FixtureFTP:
    def __init__(self, files):
        self.files = files
        self.aborted = threading.Event()

    @contextlib.contextmanager
    def connect_printer(self, access_code):
        yield self

    def require_absent(self, path):
        assert "/" + path not in self.files

    def upload(self, filename, source, count, progress):
        body = source.read()
        assert len(body) == count
        self.files["/" + filename] = body
        progress(count)

    def content_size(self, path):
        return len(self.files[path])

    def receive(self, command, consume, *, maximum):
        if command == "MLSD":
            body = b"".join(f"type=file;size={len(body)}; {path[1:]}\r\n".encode() for path, body in self.files.items())
        else:
            body = self.files[command.removeprefix("RETR ")]
        assert len(body) <= maximum
        consume(body)
        return len(body)

    def delete(self, path):
        del self.files[path]



class JobRoutesTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve(strict=True) / "state"
        service_class = WindowsControllerService if os.name == "nt" else ControllerService
        self.service = service_class(self.root, str(uuid.uuid4()))
        self.addCleanup(self.service.close)
        self.model_blocked = False
        self.report_model_checks = []

        def model_block(serial_sha256):
            self.report_model_checks.append(serial_sha256)
            return "printer_identity_unavailable" if self.model_blocked else None

        self.service.model_write_block = model_block
        self.link = MemoryLink()
        self.artifact_id = str(uuid.uuid4())
        self.service.lan_print_artifact = lambda artifact: (
            dict(sha256="a" * 64, byte_count=100, plates=[1], path=self.root / "fixture.3mf")
            if artifact == self.artifact_id else None
        )

    def attach(self, transport):
        ledgers = None if os.name == "nt" else (LanPrintJobs, PrinterStorageOperations)
        return jobs.attach(self.service, SELECTED, transport=transport, ledgers=ledgers)

    def request(self, job_id=None):
        return dict(job_id=job_id or str(uuid.uuid4()), controller_id=self.service.controller_id,
                    session_id=self.service.session_id, artifact_id=self.artifact_id,
                    artifact_sha256="a"*64, artifact_byte_count=100, plate_index=1, task_name="Synthetic cube",
                    options=dict(bed_leveling=2, flow_calibration=0, nozzle_offset_calibration=0,
                                 timelapse=False, use_ams=False),
                    mapping=dict(ams_mapping=[-1], ams_mapping2=[{"ams_id": 255, "slot_id": 255}]))

    def storage_request(self, kind, **fields):
        return dict(operation_id=str(uuid.uuid4()), controller_id=self.service.controller_id,
                    session_id=self.service.session_id, printer_serial_sha256=SERIAL_HASH,
                    kind=kind, **fields)

    def call(self, method, path, body=None, *, authorized=True):
        payload = json.dumps(body).encode() if body is not None else b""
        request = ControllerHandler.__new__(ControllerHandler)
        request.command, request.path = method, path
        request.rfile, request.wfile = io.BytesIO(payload), io.BytesIO()
        request.close_connection = False
        request.server = SimpleNamespace(service=self.service, token="synthetic-controller-token")
        request.headers = email.message.Message()
        if authorized:
            request.headers["Authorization"] = "Bearer synthetic-controller-token"
        if body is not None:
            request.headers["Content-Type"] = "application/json"
            request.headers["Content-Length"] = str(len(payload))
        request.send_response = lambda status: setattr(request, "status_code", status)
        request.send_header = lambda *_: None
        request.end_headers = lambda: None
        request.dispatch()
        return request.status_code, json.loads(request.wfile.getvalue())

    def ready(self, identifier, generation):
        self.link.listener.handle_event(dict(event="ready", job_id=identifier, token="a"*32,
                                             report_age_ms=0, printer_file="fixture.gcode.3mf"), generation)

    def test_report_only_host_refuses_routes(self):
        with self.assertRaises(ControllerError) as raised:
            with self.attach(None):
                self.fail("Missing transport must not attach")
        self.assertEqual((raised.exception.code, raised.exception.status), ("windows_job_routes_unavailable", 501))
        self.assertIsNone(self.service.lan_print)
        self.assertIsNone(self.service.printer_storage)
        self.assertEqual(self.link.sent, [])

    def test_authenticated_upload_intent_and_one_go_survive_helper_lifecycle(self):
        path = "/v1/lan-prints"
        body = self.request()
        identifier = body["job_id"]
        with self.attach(self.link):
            self.assertEqual(self.call("POST", path, body, authorized=False)[0], 401)
            bad_session = {**body, "session_id": str(uuid.uuid4())}
            self.assertEqual(self.call("POST", path, bad_session)[0], 409)
            self.assertEqual(self.call("POST", path, body)[0], 202)
            self.assertEqual(self.call("POST", path, body)[0], 200)
            self.assertEqual([item["cmd"] for item in self.link.sent], ["start"])
            self.ready(identifier, self.link.generation + 1)
            self.ready(identifier, self.link.generation)
            self.ready(identifier, self.link.generation)
            self.assertEqual([item["cmd"] for item in self.link.sent], ["start", "send"])
        with self.attach(self.link):
            _, receipt = self.call("GET", path + "/" + identifier)
            self.assertEqual(receipt["job"]["state"], "uncertain")
            self.assertEqual(self.call("POST", path, body)[0], 200)
            self.assertEqual(self.call("POST", path, self.request())[0], 409)
            self.assertEqual([item["cmd"] for item in self.link.sent], ["start", "send"])
        self.assertFalse(self.link.active)
        self.assertIsNone(self.link.listener)
        self.assertIsNone(self.link.storage_listener)

    def test_storage_listing_and_mutation_fence_use_the_same_bound_printer(self):
        path = "/v1/printer-storage/operations"
        listing = self.storage_request("list", directory_entry_id=None)
        self.model_blocked = True
        with self.attach(self.link):
            invalid = {**listing, "printer_serial_sha256": "f"*64}
            self.assertEqual(self.call("POST", path, invalid)[0], 409)
            self.assertEqual(self.call("POST", path, listing, authorized=False)[0], 401)
            self.assertEqual(self.call("POST", path, listing)[0], 201)
            identifier = listing["operation_id"]
            self.link.storage_listener.handle_event({
                "event": "storage_result", "operation_id": identifier, "outcome": "completed",
                "result": {"directory": [], "entries": [{"name": "Demo", "kind": "directory",
                                                      "size": None, "modified_ms": None}],
                           "mode": "mlsd", "skipped_lines": 0}
            }, self.link.generation)
            _, receipt = self.call("GET", path + "/" + identifier)
            self.assertEqual(receipt["operation"]["result"]["entries"][0]["name"], "Demo")
            upload = self.storage_request("store_file", artifact_id=self.artifact_id,
                                          artifact_sha256="a"*64, artifact_byte_count=100)
            code, reply = self.call("POST", path, upload)
            self.assertEqual(code, 409)
            self.assertEqual(reply["error"]["code"], "printer_identity_unavailable")
            self.assertEqual(self.report_model_checks, [SERIAL_HASH])
            self.assertEqual([item["cmd"] for item in self.link.sent], ["storage"])

    def fixture_sender(self, printer):
        file_options = {} if os.name == "nt" else {
            "new_file": lambda path, **_: os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        }
        return jobs.WindowsPrinterTransport(
            SELECTED, None, self.service.artifacts,
            model_fence=lambda: self.service.model_write_block(SERIAL_HASH),
            printer_api=printer, ftp_type=printer.ftp,
            immutable=lambda *_: io.BytesIO(b"x"*100),
            **file_options
        )

    def wait_for(self, path, payload_key, done):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            status, payload = self.call("GET", path)
            self.assertEqual(status, 200)
            if payload[payload_key]["state"] in done:
                return payload[payload_key]
            time.sleep(0.01)
        self.fail("Synthetic job did not settle")

    def wait_ready(self, sender):
        deadline = time.monotonic() + 3
        while sender.ready_generation() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertIsNotNone(sender.ready_generation())

    def test_sender_handles_explicit_success_or_unknown_without_replaying(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        for drop_reply in (False, True):
            with self.subTest(drop_reply=drop_reply):
                printer = FixturePrinter(drop_reply=drop_reply)
                sender = self.fixture_sender(printer)
                with self.attach(sender):
                    body = self.request()
                    body["mapping"] = dict(ams_mapping=[0], ams_mapping2=[{"ams_id":0,"slot_id":0}])
                    path = "/v1/lan-prints"
                    code, _ = self.call("POST", path, body)
                    self.assertEqual(code, 202)
                    receipt = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "uncertain", "failed"})
                    self.assertEqual(receipt["state"], "uncertain" if drop_reply else "printing")
                    self.assertEqual(self.call("POST", path, body)[0], 200)
                    self.assertEqual(len(printer.frames), 1)
                    sent = printer.frames[0]
                    self.assertEqual(sent["command"], "project_file")
                    self.assertEqual(sent["param"], "Metadata/plate_1.gcode")
                    self.assertEqual(printer.files["/" + sent["file"]], b"x"*100)

    def test_sender_lists_downloads_stores_and_deletes_verified_file(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        printer = FixturePrinter()
        sender = self.fixture_sender(printer)
        path = "/v1/printer-storage/operations"
        with self.attach(sender):
            def storage(kind, **fields):
                self.wait_ready(sender)
                body = self.storage_request(kind, **fields)
                status, _ = self.call("POST", path, body)
                self.assertEqual(status, 201)
                receipt = self.wait_for(path + "/" + body["operation_id"], "operation", {"completed", "failed", "uncertain"})
                self.assertEqual(receipt["state"], "completed")
                return receipt

            listing = storage("list", directory_entry_id=None)
            entry = listing["result"]["entries"][0]["entry_id"]
            download = storage("download", entry_id=entry)
            self.assertEqual(download["result"]["file"]["sha256"], hashlib.sha256(b"stored sample").hexdigest())
            stored = storage("store_file", artifact_id=self.artifact_id, artifact_sha256="a"*64, artifact_byte_count=100)
            self.assertEqual(printer.files["/" + stored["result"]["file"]["filename"]], b"x"*100)
            removed = storage("delete", entry_id=entry, download_operation_id=download["operation_id"])
            self.assertTrue(removed["result"]["deleted"])
            self.assertNotIn("/fixture.3mf", printer.files)
            self.assertEqual(printer.frames, [])

    def test_windows_ledger_checks_private_db_and_wal_paths(self):
        path = self.root / "platform.sqlite3"
        checked = []
        with patch.object(jobs, "secure_directory") as directory_check, patch.object(jobs, "file_info", side_effect=checked.append):
            database = jobs.open_private_ledger(path)
            try:
                directory_check.assert_called_once_with(path.parent, protected=True)
                self.assertEqual(database.execute("PRAGMA journal_mode").fetchone()[0], "wal")
                self.assertEqual(database.execute("PRAGMA synchronous").fetchone()[0], 2)
                self.assertGreaterEqual(checked.count(path), 2)
            finally:
                database.close()
