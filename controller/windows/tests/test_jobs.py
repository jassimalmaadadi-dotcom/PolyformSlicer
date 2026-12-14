"""Synthetic HTTP journeys through the actual durable printer ledgers."""
import contextlib
import email.message
import ftplib
import hashlib
import io
import json
import os
import socket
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
from controller.server.native_server import NativeControllerService, NativeReportSink
from controller.server.printer_storage import PrinterStorageOperations
from controller.server.service import ControllerError, ControllerService
from controller.server.task_observation import TaskStreamReceipt
from controller.windows import jobs, printer as printer_api
from controller.windows.state import WindowsControllerService
from controller.windows.ftps import FTPFailure


SELECTED = {"name": "Fixture", "host": "192.168.0.18", "serial": "SYNTHETIC0123", "access_code": "test-only"}
SERIAL_HASH = hashlib.sha256(SELECTED["serial"].encode()).hexdigest()
STANDARD_PRINT_MODELS = ("N9", "C11", "C12", "N7", "BL-P001", "BL-P002", "C13", "N6",
                         "O1S", "O1D", "O1E", "O1C2")


def a1_version(model, *, projects_only=False):
    # The A1 capture reports two N2S modules and no product name. The mini
    # capture confirms the OTA name even when project names are absent.
    modules = [{"name": "ota"}, {"name": "esp32", "hw_ver": "AP05"}]
    if model == "N1" and not projects_only:
        modules[0]["product_name"] = "Bambu Lab A1 mini"
    else:
        for module in modules:
            module["project_name"] = model
    return {"command": "get_version", "module": modules}


def rack_report(h3c, *, station, matched=True):
    # Same AMS 3H/3P report domains as the simulator's stock review fixtures.
    status = 32 if h3c else 128 if matched else 0
    return {
        "device": {"holder": {"stat": 0, "info2": 131 if h3c else 133},
                   "extruder": {"state": 1, "info": [{"id": 0}]},
                   "nozzle": {"exist": 262144, "hc": 4, "state": 0, "info": [
                       {"id": 18, "addr_id": 2, "diameter": 0.4, "type": "HS01", "stat": status,
                        "snow": (station << 8) | (2 if matched else 3)}]}},
        "ams": {"ams_exist_bits": "2000" if h3c else "4000", "tray_exist_bits": "40000000" if h3c else "8000000000",
                "ams": [{"id": str(station), "info": "e06" if h3c else "e07",
                         "tray": [{"id": "2", "tray_type": "PLA", "tray_info_idx": "GFA00", "tray_color": "EBEBEBFF"}]}]},
    }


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
    def __init__(self, *, drop_reply=False, model="O1C2", a1_status=None, versions=(), status_updates=()):
        self.drop_reply = drop_reply
        self.model = model
        self.a1_status = a1_status
        self.versions = iter(versions)
        self.status_updates = iter(status_updates)
        self.status_update = {}
        self.frames = []
        self.reports = []
        self.files = {"/fixture.3mf": b"stored sample"}
        self.port = 0
        self.closed = threading.Event()

    def shutdown(self, how):
        if how != socket.SHUT_RDWR:
            raise AssertionError("Unexpected shutdown mode")
        self.closed.set()

    @contextlib.contextmanager
    def mqtt_session(self, printer, anchors):
        yield self

    def getpeercert(self, *, binary_form):
        return b"fixture certificate"

    def trust_context(self, anchors):
        return None, None

    def request_status(self, client, serial, sequence):
        state = "RUNNING" if self.frames and (not self.drop_reply or self.a1_status) else "IDLE"
        report = dict(command="push_status", msg=0, gcode_state=state,
                      ams={"ams": [{"id": "0", "tray": [{"id": "0", "tray_type": "PLA"}]}]})
        if self.model is not None:
            report["printer_type"] = self.model
        self.status_update = next(self.status_updates, self.status_update)
        report.update(self.status_update)
        if self.frames:
            report["gcode_file"] = self.frames[-1]["file"]
            if self.a1_status is not None:
                report["subtask_id"] = self.frames[-1]["subtask_id"] if self.a1_status == "matching" else "0"
        self.reports.append({"print": report})
    def request_version(self, client, serial, sequence):
        if (version := next(self.versions, None)) is not None:
            if version.get("sequence_id") == "echo":
                version = dict(version, sequence_id=str(sequence))
            self.reports.append({"info": version})

    def receive_report(self, client, serial, *, timeout, fresh_only=False):
        if self.closed.is_set():
            raise ConnectionAbortedError()
        if not self.reports:
            raise TimeoutError()
        return json.dumps(self.reports.pop(0)).encode()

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
            self.reports.append({"print": dict(command="project_file", sequence_id=payload["sequence_id"], result="success")})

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
        service_class = WindowsControllerService if os.name == "nt" else NativeControllerService
        self.service = service_class(self.root, str(uuid.uuid4()))
        self.addCleanup(self.service.close)
        self.model_blocked = False
        self.report_model_checks = []

        def model_block(serial_sha256, *, a1_project=False):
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
        request.server = SimpleNamespace(service=self.service, token="synthetic-controller-token",
                                         mobile_connections=self.service.mobile_connections)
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

    def fixture_sender(self, printer, *, rack_worker=False):
        file_options = {} if os.name == "nt" else {
            "new_file": lambda path, **_: os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        }
        return jobs.WindowsPrinterTransport(
            SELECTED, None, self.service.artifacts,
            model_fence=lambda *, a1_project: self.service.model_write_block(SERIAL_HASH, a1_project=a1_project),
            print_model=lambda: printer_api.current_print_model_code(self.service, SERIAL_HASH),
            rack_model=(lambda: self.service.lan_rack_printer_model(SERIAL_HASH)) if rack_worker else None,
            printer_api=printer, ftp_type=printer.ftp,
            immutable=lambda *_: io.BytesIO(b"x"*100),
            **file_options
        )

    @contextlib.contextmanager
    def model_reports(self, *, model=None, version=None, version_first=False):
        # Use the real report sink, model write fence and host model lookup.
        original = self.service.model_write_block
        self.service.model_write_block = ControllerService.model_write_block.__get__(self.service)
        session = str(uuid.uuid4())
        sink = NativeReportSink(self.service, SELECTED["serial"], session, SERIAL_HASH)
        def send(report):
            sink.receive(json.dumps(report).encode(), TaskStreamReceipt(
                session, SERIAL_HASH, sink.last_sequence + 1, time.time(), time.monotonic()))
        status = dict(command="push_status", msg=0, gcode_state="IDLE")
        if model is not None:
            status["printer_type"] = model
        try:
            if version_first and version is not None:
                send({"info": version})
            send({"print": status})
            if not version_first and version is not None:
                send({"info": version})
            yield send
        finally:
            sink.disconnect()
            self.service.model_write_block = original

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
        scenarios = [(model, False) for model in STANDARD_PRINT_MODELS] + [("O1C2", True)]
        for model, drop_reply in scenarios:
            with self.subTest(model=model, drop_reply=drop_reply), self.model_reports(model=model):
                printer = FixturePrinter(drop_reply=drop_reply, model=model)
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
                    self.assertEqual(sent["url"], "ftp:///" + sent["file"])
                    self.assertEqual(sent["subtask_id"], "0")
                    self.assertEqual(printer.files["/" + sent["file"]], b"x"*100)

    def test_product_h2c_verified_a4_right_and_final_recheck(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        version = dict(command="get_version", sequence_id="echo", module=[dict(name="ota", product_name="Bambu Lab H2C")])
        legacy = dict(stat=0, pos=1, info=1)
        holders = {"legacy": legacy, "uncalibrated": dict(legacy, info=0), "ab": dict(stat=0, info2=129)}
        changed = {"empty": {}, "bool": dict(info=True), "null": dict(legacy, info2=None),
                   "malformed": dict(legacy, info2=False), "blank": dict(legacy, info2=""),
                   "unknown": dict(legacy, info2=30), "h3c": dict(legacy, info2=131),
                   "p3c": dict(legacy, info2=133), "busy": dict(legacy, stat=1)}
        def status(fault=""):
            result = dict(fun="0" if fault == "fun" else "1000000000000000",
                          device=dict(extruder=dict(state=2, info=[dict(id=0), dict(id=0 if fault == "ids" else 1)]),
                                      nozzle=dict(info=[dict(id=16, type="HH01" if fault == "flow" else "HS01", diameter=0.6 if fault == "size" else 0.4,
                                                             stat=1 if fault == "stat" else 0)])),
                          ams=dict(ams_exist_bits="1", tray_exist_bits="0" if fault == "removed" else "8",
                                   ams=[dict(id="0", info="103" if fault == "left" else "003", tray=[
                                       dict(id="3", tray_type="PETG" if fault == "material" else "PLA",
                                            tray_color="00000000" if fault == "color" else "ABCDEF12")])]))
            if fault == "code":
                result["printer_type"] = "O1C2"
            if fault == "firmware":
                result["upgrade_state"] = dict(consistency_request=True)
            if fault == "running":
                result["gcode_state"] = "RUNNING"
            return result
        for fault in ("", *holders, *changed, "running", "ids", "fun", "removed", "color", "left", "material", "size", "stat", "code",
                      "wrong", "sequence", "missing", "flow", "firmware", "alias", "collision", "retarget"):
            with self.subTest(fault=fault), self.model_reports(version=version) as send:
                updates = [status(), status(), status(fault)]
                if fault:
                    for update in updates:
                        update["device"]["holder"] = holders.get(fault, legacy)
                    if fault in changed:
                        updates[-1]["device"]["holder"] = changed[fault]
                alias = fault in ("alias", "collision", "retarget")
                if alias:
                    for update in updates:
                        nozzle = update["device"]["nozzle"]
                        nozzle["tar_id"] = 18
                        nozzle["info"][0]["id"] = 0
                    if fault == "collision":
                        nozzle["info"].append(dict(nozzle["info"][0], id=18))
                    if fault == "retarget":
                        nozzle["tar_id"] = 17
                wire = 18 if alias else 16
                versions = [version, version]
                if fault != "missing":
                    versions.append({"wrong": dict(version, module=[dict(name="ota", product_name="Bambu Lab H2D")]),
                                     "sequence": dict(version, sequence_id="0")}.get(fault, version))
                printer = FixturePrinter(model=None, versions=versions, status_updates=updates)
                with self.attach(self.fixture_sender(printer, rack_worker=True)):
                    path = "/v1/lan-prints"
                    self.assertNotIn("h2c_product_review", self.service.status()["lan_print"])
                    send(dict(print=dict(command="push_status", msg=0, gcode_state="IDLE", **updates[0])))
                    current = self.service.status()
                    self.assertEqual(current["lan_print"]["h2c_product_review"], 1)
                    self.assertEqual(current["lan_print"]["h2c_tool_review"], 1)
                    self.assertEqual(current["lan_print"]["feed_review"], 1)
                    self.assertIsNone(current["printer_model_evidence"]["printer_type"])
                    body = self.request()
                    body["options"]["use_ams"] = True
                    body["mapping"] = dict(ams_mapping=[3], ams_mapping2=[dict(ams_id=0, slot_id=3)], nozzle_mapping=[wire])
                    body["feed_review"] = dict(schema_version=2, product_name="Bambu Lab H2C",
                        printer_serial_sha256=SERIAL_HASH, subscription_id=current["printer_model_subscription"]["session_id"],
                        artifact_sha256="a"*64, plate_index=1, tools=[dict(id=wire, diameter_um=400, actual_id=0 if alias else wire, nozzle_type="HS01")],
                        feeds=[dict(index=0, ams_id=0, slot_id=3, physical=0, material="PLA", color="#ABCDEF12")],
                        nozzle_mapping=[wire])
                    self.assertEqual(self.call("POST", path, body)[0], 202)
                    job = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "failed", "uncertain"})
                    accepted = fault in ("", "alias") or fault in holders
                    self.assertEqual(job["state"], "printing" if accepted else "failed")
                    self.assertEqual(len(printer.frames), int(accepted))
                    if accepted:
                        self.assertEqual(printer.frames[0]["ams_mapping"], [3])
                        self.assertEqual(printer.frames[0]["nozzle_mapping"], [wire])
                        self.assertNotIn("feed_review", printer.frames[0])

    def test_coded_h2c_pins_type_with_legacy_and_enhanced_clients_and_rechecks_owner(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        for fault in ("", "flow", "legacy", "owner", "missing"):
            with self.subTest(fault=fault), self.model_reports(model="O1C2"):
                def status(kind):
                    return dict(device=dict(nozzle=dict(info=[dict(id=16, type=kind, stat=0, diameter=0.4)])),
                                ams=dict(ams_exist_bits="1", tray_exist_bits="8", ams=[dict(id="0", info="003",
                                    tray=[dict(id="3", tray_color="ABCDEF12", tray_type="PLA")])]))
                printer = FixturePrinter(status_updates=[status("HS01"), status("HS01"),
                    status(None if fault == "missing" else "HH01" if fault in ("flow", "legacy") else "HS01")])
                sender = self.fixture_sender(printer, rack_worker=True)
                with self.attach(sender):
                    self.assertEqual(self.service.status()["lan_print"]["h2c_tool_review"], 1)
                    body = self.request()
                    body["options"]["use_ams"] = True
                    body["mapping"] = dict(ams_mapping=[3], ams_mapping2=[dict(ams_id=0, slot_id=3)], nozzle_mapping=[16])
                    tool = dict(id=16, diameter_um=400)
                    if fault != "legacy":
                        tool.update(nozzle_type="HS01", actual_id=16)
                    body["feed_review"] = dict(schema_version=1, printer_type="O1C2", printer_serial_sha256=SERIAL_HASH,
                        subscription_id=self.service._native_model_sink.session, artifact_sha256="a"*64, plate_index=1,
                        tools=[tool], nozzle_mapping=[16],
                        feeds=[dict(index=0, ams_id=0, slot_id=3, physical=0, material="PLA", color="#ABCDEF12")])
                    def authorized():
                        return fault != "owner" or not sender.pending or not sender.pending[2].is_set()
                    authorized.require = lambda *a, **k: None
                    self.service.lan_print.submit(body, authorized=authorized)
                    job = self.wait_for("/v1/lan-prints/" + body["job_id"], "job", {"failed", "printing", "uncertain"})
                    self.assertEqual(job["state"], "failed" if fault else "printing")
                    self.assertEqual(len(printer.frames), 0 if fault else 1)

    def test_reviewed_two_color_permutation_crosses_each_non_rack_sender(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        for model in (*STANDARD_PRINT_MODELS, "N1", "N2S"):
            with self.subTest(model=model), self.model_reports(model=model):
                dual = model in ("N6", "O1D", "O1E", "O1C2")
                unit = 16 if model == "N9" else 0
                info = "005" if model == "N9" else "002" if model in ("N1", "N2S") else "003"
                status = dict(nozzle_diameter="0.4", ams=dict(
                    ams_exist_bits="1000" if unit else "1", tray_exist_bits="5000000" if unit else "5",
                    ams=[dict(id=str(unit), info=info, tray=[
                        dict(id="0", tray_type="PLA", tray_color="112233FF"),
                        dict(id="2", tray_type="PETG", tray_color="ABCDEF12")])]))
                if dual:
                    status["device"] = dict(nozzle=dict(info=[
                        dict(id=0, diameter=0.4, stat=0, type="HS01"), dict(id=1, diameter=0.6, stat=0)]))
                is_a1 = model in ("N1", "N2S")
                printer = FixturePrinter(model=model, drop_reply=is_a1, a1_status="matching" if is_a1 else None,
                                         status_updates=[status])
                with self.attach(self.fixture_sender(printer, rack_worker=True)):
                    body = self.request()
                    body["options"]["use_ams"] = True
                    body["mapping"] = dict(ams_mapping=[unit*4 + 2, unit*4],
                                           ams_mapping2=[dict(ams_id=unit, slot_id=i) for i in (2, 0)])
                    body["feed_review"] = dict(schema_version=1, printer_serial_sha256=SERIAL_HASH,
                        printer_type=model, subscription_id=self.service._native_model_sink.session,
                        artifact_sha256="a"*64, plate_index=1, tools=[dict(id=0, diameter_um=400)],
                        feeds=[dict(index=0, ams_id=unit, slot_id=2, physical=0, material="PETG", color="#ABCDEF12"),
                               dict(index=1, ams_id=unit, slot_id=0, physical=0, material="PLA", color="#112233FF")],
                        nozzle_mapping=[])
                    path = "/v1/lan-prints"
                    self.assertEqual(self.call("POST", path, body)[0], 202)
                    receipt = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "failed", "uncertain"})
                    self.assertEqual(receipt["state"], "printing")
                    self.assertEqual(len(printer.frames), 1)
                    self.assertEqual(printer.frames[0]["ams_mapping2"], body["mapping"]["ams_mapping2"])

    def test_dual_nozzle_external_holder_cannot_prove_the_selected_side(self):
        from controller.windows.sender import feed_matches
        for model in ("N6", "O1D", "O1E", "O1C2"):
            for holder in (254, 255):
                with self.subTest(model=model, holder=holder):
                    review = dict(printer_type=model, tools=[dict(id=1, diameter_um=400)],
                                  feeds=[dict(ams_id=holder, slot_id=0, physical=1, material="PLA")])
                    status = dict(printer_type=model, vt_tray=dict(id=str(holder), tray_type="PLA"),
                                  device=dict(nozzle=dict(info=[dict(id=0, diameter=0.6, stat=0),
                                                                dict(id=1, diameter=0.4, stat=0)])))
                    self.assertFalse(feed_matches(status, review, model))

    def test_reviewed_ams_and_external_recheck_before_go(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        for unit, change in ((0, None), (254, None), (255, None), (0, "removed"), (0, "material"),
                             (0, "nozzle"), (254, "wrong_holder"), (255, "missing_type")):
            with self.subTest(unit=unit, change=change):
                def status(fault):
                    tray = dict(id="0", tray_type="PETG" if fault == "material" else "PLA", tray_color="ABCDEF12")
                    return dict(nozzle_diameter="0.6" if fault == "nozzle" else "0.4",
                        ams=dict(ams_exist_bits="1", tray_exist_bits="0" if fault == "removed" else "1",
                                 ams=[dict(id="0", info="002", tray=[tray])]),
                        vt_tray=dict(id=str(255 if fault == "wrong_holder" else unit),
                                     tray_type="" if fault == "missing_type" else "PLA"))
                printer = FixturePrinter(drop_reply=True, model="N1", a1_status="matching",
                                         status_updates=[status(None), status(None), status(change)])
                with self.model_reports(model="N1"), self.attach(self.fixture_sender(printer, rack_worker=True)):
                    body = self.request()
                    body["options"]["use_ams"] = unit == 0
                    body["mapping"] = dict(ams_mapping=[0 if unit == 0 else -1],
                                           ams_mapping2=[dict(ams_id=unit, slot_id=0)])
                    body["feed_review"] = dict(schema_version=1, printer_serial_sha256=SERIAL_HASH,
                        printer_type="N1", subscription_id=self.service._native_model_sink.session,
                        artifact_sha256="a"*64, plate_index=1, tools=[dict(id=0, diameter_um=400)],
                        feeds=[dict(index=0, ams_id=unit, slot_id=0, physical=0,
                                    material="PLA", color="#ABCDEF12" if unit == 0 else "")], nozzle_mapping=[])
                    path = "/v1/lan-prints"
                    self.assertEqual(self.call("POST", path, body)[0], 202)
                    job = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "failed"})
                    self.assertEqual(job["state"], "failed" if change else "printing")
                    self.assertEqual(self.call("POST", path, body)[0], 200)
                    self.assertEqual(len(printer.frames), 0 if change else 1)
                    if not change:
                        self.assertEqual(printer.frames[0]["ams_mapping2"], body["mapping"]["ams_mapping2"])
                        self.assertNotIn("feed_review", printer.frames[0])

    def test_upload_failures_keep_stage_but_never_echo_server_text(self):
        for error, expected in [
            (FTPFailure("session_not_resumed"), "upload_session_not_resumed"),
            (FTPFailure("integrity_mismatch"), "upload_integrity_mismatch"),
            (ftplib.error_perm("530 fixture"), "authentication_rejected"),
            (ftplib.error_perm("522 fixture"), "upload_protocol_rejected"),
            (ftplib.error_temp("452 fixture"), "upload_remote_rejected"),
            (ConnectionResetError("fixture"), "upload_connection_failed"),
            (TimeoutError("fixture"), "upload_timeout")]:
            self.assertEqual(jobs.WindowsPrinterTransport._print_failure(error, "upload"), expected)

    def test_a1_status_parser_and_silence_then_recovery(self):
        sender = self.fixture_sender(FixturePrinter())
        for state, expected in (("PAUSE", "attention"), ("FAILED", "attention"), ("FINISH", "completed"),
                                ("PREPARE", "preparing"), ("RUNNING", "printing")):
            for task in (42, "42", "042", 42.0, True, "43"):
                record = dict(command="push_status", gcode_state=state, subtask_id=task)
                self.assertEqual(sender._a1_start_state(record, "42"),
                                 expected if type(task) in (int, str) and str(task) == "42" else None)
        events = []
        sender._event = lambda event, **values: events.append(values["state"])
        replies = iter([printer_api.ReportIdleTimeout(), dict(command="push_status", gcode_state="RUNNING", subtask_id=42)])
        def read(*_, **__):
            value = next(replies)
            if isinstance(value, TimeoutError):
                raise value
            return value
        sender._read_report = read
        sender._watch_a1(None, "fixture", "42", None)
        self.assertEqual(events, ["printing"])

    def test_a1_family_requires_exact_task_id_when_the_command_reply_is_lost(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        for model in ("N1", "N2S"):
            for observation in ("matching", "other"):
                with self.subTest(model=model, observation=observation):
                    printer = FixturePrinter(drop_reply=True, model=model, a1_status=observation)
                    with self.model_reports(model=model), self.attach(self.fixture_sender(printer)):
                        body = self.request()
                        body["mapping"] = dict(ams_mapping=[0], ams_mapping2=[{"ams_id":0,"slot_id":0}])
                        path = "/v1/lan-prints"
                        self.assertEqual(self.call("POST", path, body)[0], 202)
                        receipt = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "uncertain"})
                        self.assertEqual(receipt["state"], "printing" if observation == "matching" else "uncertain")
                        self.assertEqual(self.call("POST", path, body)[0], 200)
                        self.assertEqual(len(printer.frames), 1)
                        sent = printer.frames[0]
                        task_id = str(int.from_bytes(uuid.UUID(body["job_id"]).bytes[:4], "big") % (2**31 - 1) + 1)
                        self.assertEqual(sent["url"], "ftp://" + sent["file"])
                        for field in ("task_id", "subtask_id", "project_id"):
                            self.assertEqual(sent[field], task_id)
                        if observation != "matching":
                            self.assertEqual(self.call("POST", path + "/" + body["job_id"] + "/acknowledge",
                                                       {"checked": True})[0], 200)

    def test_version_only_a1_reaches_the_same_guarded_http_print_path(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        for model, version_first, projects_only in (("N1", True, False), ("N1", False, True), ("N2S", False, True)):
            with self.subTest(model=model, version_first=version_first, projects_only=projects_only):
                version = a1_version(model, projects_only=projects_only)
                updates = []
                if version_first:
                    version["sequence_id"] = "0"
                    updates.append({"ams": {"ams": []}, "vir_slot": [{"id": "254", "tray_type": "PLA"}]})
                printer = FixturePrinter(model=None, drop_reply=True, a1_status="matching", versions=[version]*3,
                                         status_updates=updates)
                with self.model_reports(version=version, version_first=version_first), self.attach(self.fixture_sender(printer)):
                    self.assertEqual(printer_api.current_print_model_code(self.service, SERIAL_HASH), model)
                    _, status = self.call("GET", "/v1/status")
                    self.assertEqual(status["lan_print"]["a1_version_printer_type"], model)
                    _, evidence = self.service._native_model_sink.model_status()
                    self.assertIsNone(evidence.get("printer_type") if evidence is not None else None)
                    if projects_only:
                        self.assertIsNotNone(self.service.model_write_block(SERIAL_HASH))
                        store = self.storage_request("store_file", artifact_id=self.artifact_id,
                                                     artifact_sha256="a"*64, artifact_byte_count=100)
                        self.assertEqual(self.call("POST", "/v1/printer-storage/operations", store)[0], 409)
                    path, body = "/v1/lan-prints", self.request()
                    tray = 254 if updates else 0
                    body["mapping"] = dict(ams_mapping=[tray], ams_mapping2=[{"ams_id": tray, "slot_id": 0}])
                    self.assertEqual(self.call("POST", path, body)[0], 202)
                    receipt = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "failed", "uncertain"})
                    self.assertEqual(receipt["state"], "printing")
                    self.assertEqual(self.call("POST", path, body)[0], 200)
                    self.assertEqual(len(printer.frames), 1)
                    sent = printer.frames[0]
                    self.assertEqual(sent["url"], "ftp://" + sent["file"])
                    self.assertNotEqual(sent["subtask_id"], "0")
                    self.assertEqual(sent["ams_mapping2"], body["mapping"]["ams_mapping2"])

    def test_a1_model_must_still_match_on_the_command_session(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        mini = a1_version("N1")
        wrong_version = a1_version("N2S")
        for versions, expected_uploads in (([wrong_version], 0), ([], 0), ([mini, mini, wrong_version], 1)):
            with self.subTest(versions=len(versions)), self.model_reports(version=mini):
                printer = FixturePrinter(model=None, versions=versions)
                with self.attach(self.fixture_sender(printer)):
                    path, body = "/v1/lan-prints", self.request()
                    body["mapping"] = dict(ams_mapping=[0], ams_mapping2=[{"ams_id":0,"slot_id":0}])
                    self.assertEqual(self.call("POST", path, body)[0], 202)
                    receipt = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "failed", "uncertain"})
                    self.assertEqual(receipt["state"], "failed")
                    self.assertEqual(len(printer.files) - 1, expected_uploads)
                    self.assertEqual(printer.frames, [])

    def test_conflicting_or_board_only_a1_cannot_admit_a_print(self):
        invalid = a1_version("N1")
        invalid["module"][1]["hw_ver"] = "AP04"
        board_only = {"command": "get_version", "module": [{"name": "esp32", "hw_ver": "AP05"}]}
        mini = a1_version("N1", projects_only=True)
        ota, board = mini["module"]
        invalid_projects = [
            [ota, {"name": "esp32", "hw_ver": "AP05"}], [{"name": "ota"}, board],
            [ota, dict(board, project_name="N2S")], [ota, dict(board, hw_ver="AP04")],
            [ota, dict(board, product_name="Bambu Lab A1")],
            [dict(ota, product_name="Bambu Lab A1"), board], [dict(ota, product_name=None), board],
            [ota, ota, board], [ota, board, board],
        ]
        failures = [("N2S", a1_version("N1")), ("N2S", mini), (None, invalid), (None, board_only)]
        failures.extend((None, dict(mini, module=modules)) for modules in invalid_projects)
        failures.extend(("N1", dict(mini, module=modules)) for modules in invalid_projects)
        for model, version in failures:
            with self.subTest(model=model, version=version), self.model_reports(model=model, version=version):
                printer = FixturePrinter(model=model)
                with self.attach(self.fixture_sender(printer)):
                    self.assertEqual(self.call("POST", "/v1/lan-prints", self.request())[0], 409)
                    self.assertEqual(printer.frames, [])

    def test_rack_models_remain_gated_without_a_windows_rack_worker(self):
        for model in ("N10", "N11"):
            with self.subTest(model=model), self.model_reports(model=model):
                printer = FixturePrinter(model=model)
                with self.attach(self.fixture_sender(printer)):
                    self.assertEqual(self.call("POST", "/v1/lan-prints", self.request())[0], 409)
                    self.assertEqual(printer.frames, [])

    def rack_request(self, h3c, station):
        model = "Bambu Lab H3C" if h3c else "Bambu Lab P3C"
        body = self.request()
        body["options"]["use_ams"] = True
        body["mapping"] = dict(ams_mapping=[30 if h3c else 39], ams_mapping2=[{"ams_id":station,"slot_id":2}])
        body["rack_review"] = dict(printer_model=model, printer_serial_sha256=SERIAL_HASH,
                                   feeds=[dict(ams_id=station, slot_id=2, material="PLA", color="#EBEBEBFF",
                                               filament_id="GFA00", preset_id="", nozzle_diameter_um=400, nozzle_flow=0)])
        return body

    def test_reviewed_rack_models_recheck_engagement_and_publish_once(self):
        self.service.lan_print_artifact = lambda _: dict(
            sha256="a"*64, byte_count=100, plates=[1], path=self.service.artifacts/"fixture.3mf")
        for h3c, model, station in ((True, "N10", 32), (False, "N11-V2", 47)):
            valid = rack_report(h3c, station=station)
            changed = rack_report(h3c, station=station, matched=False)
            scenarios = [([changed], "failed", 0), ([valid, valid, changed], "failed", 1),
                         ([valid], "printing", 1)]
            if h3c:
                unqualified_engagement = rack_report(h3c, station=station)
                unqualified_engagement["device"]["nozzle"]["info"][0]["stat"] = 3 << 6
                scenarios.insert(0, ([unqualified_engagement], "failed", 0))
            for phases, outcome, uploads in scenarios:
                with self.subTest(model=model, outcome=outcome, uploads=uploads), self.model_reports(model=model):
                    printer = FixturePrinter(model=model, status_updates=phases)
                    with self.attach(self.fixture_sender(printer, rack_worker=True)):
                        body, path = self.rack_request(h3c, station), "/v1/lan-prints"
                        _, status = self.call("GET", "/v1/status")
                        self.assertEqual(status["lan_print"]["rack_print_review"], 1)
                        self.assertEqual(status["lan_print"]["rack_printer_model"], body["rack_review"]["printer_model"])
                        self.assertEqual(self.call("POST", path, self.request())[0], 409)
                        self.assertEqual(self.call("POST", path, body)[0], 202)
                        receipt = self.wait_for(path + "/" + body["job_id"], "job", {"printing", "failed", "uncertain"})
                        self.assertEqual(receipt["state"], outcome)
                        self.assertEqual(len(printer.files) - 1, uploads)
                        self.assertEqual(len(printer.frames), int(outcome == "printing"))
                        if printer.frames:
                            self.assertEqual(self.call("POST", path, body)[0], 200)
                            sent = printer.frames[0]
                            self.assertEqual(sent["url"], "ftp:///" + sent["file"])
                            self.assertEqual(sent["ams_mapping"], body["mapping"]["ams_mapping"])
                            self.assertEqual(sent["ams_mapping2"], body["mapping"]["ams_mapping2"])
                            self.assertNotIn("rack_review", sent)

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
            # The owner can disappear after the final file digest and
            # second printer check while another owner still passes the fence.
            self.wait_ready(sender)
            def grant(): return True
            grant.require = lambda *a, **k: None
            scoped_list = self.storage_request("list", directory_entry_id=None)
            self.service.printer_storage.submit(scoped_list, authorized=grant)
            scoped = self.wait_for(path + "/" + scoped_list["operation_id"], "operation", {"completed", "failed"})
            scoped_entry = next(e["entry_id"] for e in scoped["result"]["entries"] if e["name"] == "fixture.3mf")
            scoped_copy = storage("download", entry_id=scoped_entry)
            self.wait_ready(sender)
            before = sender._idle
            calls = 0
            def idle(client):
                nonlocal calls
                result = before(client)
                calls += 1
                return result
            def authorized():
                return calls < 2
            authorized.owns = lambda *a: True
            authorized.require = lambda *a, **k: None
            with patch.object(sender, "_idle", side_effect=idle):
                body = self.storage_request("delete", entry_id=scoped_entry, download_operation_id=scoped_copy["operation_id"])
                self.service.printer_storage.submit(body, authorized=authorized)
                failed = self.wait_for(path + "/" + body["operation_id"], "operation", {"failed", "completed", "uncertain"})
                self.assertEqual(failed["state"], "failed")
                self.assertIn("/fixture.3mf", printer.files)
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
