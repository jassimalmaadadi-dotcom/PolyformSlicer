"""Paired multi-printer requests through the real handler and Mac ledger composition.

Only the two transport boundaries are synthetic. No sockets or account access.
"""
from contextlib import ExitStack
from concurrent.futures import ThreadPoolExecutor
from email.message import Message
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

from controller import further_printers as fleet
from controller.server import native_server as native
from controller.server.http_server import ControllerHandler
from controller.server.lan_print import H2C_PRODUCT_HELPER_VERSION
from controller.server.printer_recovery import promotion_blocked
from controller.server.supervised_server import start_lan_print
from controller.server.task_observation import TaskStreamReceipt


def uid():
    return str(uuid.uuid4())


def digest(selected):
    return hashlib.sha256(selected["serial"].encode()).hexdigest()


PRIMARY, SECOND, THIRD = [dict(name=f"Printer {i}", host=f"192.168.2.{i}", serial=f"SYNTHETIC{i:03}")
                          for i in (1, 2, 3)]


class Helper:
    def __init__(self, config, *, printer_host, serial, artifacts_root):
        self.host, self.serial, self.root = printer_host, serial, artifacts_root
        self.lines, self.stopped = [], False

    def start(self): pass
    def shutdown(self): self.stopped = True
    def helper_state(self): return "ready"
    def snapshot(self): return {"version": H2C_PRODUCT_HELPER_VERSION}
    def ready_generation(self): return 1

    def send(self, data, *, generation):
        assert generation == 1 and not self.stopped
        self.lines.append(data)
        if data["cmd"] == "nozzle_mapping":
            self.listener.handle_event(dict(event="nozzle_mapping", request_id=data["request_id"], reply={"mapping": [1]}))
        return True

    def ready(self, job):
        self.listener.handle_event(dict(event="ready", job_id=job, token="a" * 32, report_age_ms=0,
                                        printer_file="fixture.gcode.3mf"), 1)

    def storage(self, op, result):
        self.storage_listener.handle_event(dict(event="storage_result", operation_id=op["operation_id"],
                                               outcome="completed", result=result), 1)


class Monitor:
    def __init__(self, child, config):
        self.key = hashlib.sha256(config["expectedPrinterSerial"].encode()).hexdigest()
        self.sink = native.NativeReportSink(child, config["expectedPrinterSerial"], uid(), self.key)

    def start(self):
        self.sink.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","printer_type":"N1"}}',
                          TaskStreamReceipt(self.sink.session, self.key, 1, time.time(), time.monotonic()))

    def close(self): self.sink.disconnect()


class PrinterContextTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.service = native.NativeControllerService(self.root / "state", uid())
        self.addCleanup(self.service.close)
        self.store = fleet.FileStore(self.root / fleet.NAME, b"test-scope")
        self.service.configure_fleet(self.store, PRIMARY["serial"], PRIMARY["host"], PRIMARY["name"])
        self.worker = dict(expectedPrinterSerial=PRIMARY["serial"], reports={"host": PRIMARY["host"]},
                           lan_print={"enabled": True})
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(patch("controller.server.supervised_server.PrinterLink", Helper))
        self.stack.enter_context(patch.object(native, "NativeReports", Monitor))
        jobs, self.primary = start_lan_print(self.service, self.worker)
        self.stack.callback(jobs.close)
        self.stack.callback(self.service.printer_storage.close)
        self.stack.callback(self.primary.shutdown)
        self.service.lan_print_artifact = lambda _: dict(path=self.service.artifacts / "example.3mf",
                                                         plates=[1], sha256="a" * 64, byte_count=50)
        self.installations = dict(ipad=uid(), iphone=uid())
        self.sessions = dict(ipad=uid(), iphone=uid())
        self.revision = 0
        self.publish("ipad", SECOND)
        self.publish("iphone", THIRD)
        self.enroll([SECOND, THIRD])
        self.restart()

    def restart(self):
        self.contexts = native.start_printer_contexts(self.service, self.root, self.worker)
        self.stack.callback(self.contexts.close)

    def publish(self, device, *printers):
        self.revision += 1
        self.service.printer_fleet.publish(dict(
            schema_version=1, installation_id=self.installations[device], device_class=device, session_id=self.sessions[device],
            controller_session_id=self.service.session_id, revision=self.revision,
            printers=[dict(id=digest(p), name=p["name"], host=p["host"]) for p in printers],
            selected_printer_id=digest(printers[0]) if printers else None, observations=[]))

    def enroll(self, printers, scope=None):
        fleet._write_private_json(self.root / "print-printers.json",
                                  dict(schema_version=1, scope=scope or self.store.scope, printers=printers))

    def call(self, selected, suffix="status", *, device="ipad", body=None, authorized=True, headers=None):
        request = ControllerHandler.__new__(ControllerHandler)
        request.command = "POST" if body is not None else "GET"
        prefix = "/v1/" if selected is None else "/v1/printers/" + digest(selected) + "/"
        request.path = prefix + suffix
        payload = json.dumps(body).encode() if body is not None else b""
        request.rfile, request.wfile = io.BytesIO(payload), io.BytesIO()
        request.close_connection = False
        request.server = SimpleNamespace(service=self.service, token="synthetic",
                                         mobile_connections=self.service.mobile_connections)
        request.headers = Message()
        if authorized:
            request.headers["Authorization"] = "Bearer synthetic"
        if device:
            request.headers["X-Polyform-Device-Class"] = device
            request.headers["X-Polyform-Installation-ID"] = self.installations[device]
            request.headers["X-Polyform-Mobile-Session"] = self.sessions[device]
        if body is not None:
            request.headers["Content-Type"] = "application/json"
            request.headers["Content-Length"] = str(len(payload))
        for key, value in (headers or {}).items():
            request.headers[key] = value
        request.send_response = lambda status: setattr(request, "status_code", status)
        request.sent = {}
        request.send_header = request.sent.__setitem__
        request.end_headers = lambda: None
        request.dispatch()
        self.last_headers = request.sent
        data = request.wfile.getvalue()
        return request.status_code, data if request.status_code == 206 else json.loads(data)

    def review(self, selected, device="ipad"):
        code, status = self.call(selected, device=device)
        self.assertEqual(code, 200, status)
        self.assertEqual(status["controller_id"], self.service.controller_id)
        self.assertEqual(status["session_id"], self.service.session_id)
        self.assertEqual(status["printer"]["identity"]["serial_sha256"], digest(selected))
        self.assertNotIn("printer_fleet", status)
        self.assertNotIn(selected["serial"], str(status))
        return dict(job_id=uid(), artifact_id=uid(), task_name="Synthetic", controller_id=status["controller_id"],
                    session_id=status["session_id"], artifact_sha256="a"*64, artifact_byte_count=50, plate_index=1,
                    options=dict(bed_leveling=2, flow_calibration=0, nozzle_offset_calibration=0, timelapse=False, use_ams=True),
                    mapping=dict(ams_mapping=[0], ams_mapping2=[dict(ams_id=0, slot_id=0)]),
                    feed_review=dict(schema_version=1, printer_serial_sha256=digest(selected), printer_type="N1",
                                     subscription_id=status["printer_model_subscription"]["session_id"],
                                     artifact_sha256="a"*64, plate_index=1, tools=[dict(id=0, diameter_um=400)],
                                     feeds=[dict(index=0, ams_id=0, slot_id=0, physical=0, material="PLA", color="#001122FF")],
                                     nozzle_mapping=[]))

    def test_only_the_registered_installation_can_use_the_enrolled_scope(self):
        self.assertEqual(self.call(SECOND, authorized=False)[0], 401)
        for target, options in [(PRIMARY, {}), (SECOND, dict(device=None)), (SECOND, dict(device="iphone")),
                                (SECOND, dict(headers={"X-Polyform-Device-Class": "ipad"})),
                                (THIRD, {}), (SECOND, dict(suffix="jobs")), (SECOND, dict(suffix="health"))]:
            self.assertEqual(self.call(target, **options)[0], 404)
        for invalid in ([PRIMARY], [SECOND, SECOND], [dict(SECOND, host=PRIMARY["host"])],
                        [dict(SECOND, access_code="forbidden")], [dict(SECOND, host="127.0.0.1")]):
            self.enroll(invalid)
            self.assertEqual(self.call(SECOND)[0], 404)
        self.enroll([SECOND], scope="0" * 64)
        self.assertEqual(self.call(SECOND)[0], 404)
        self.enroll([SECOND])
        self.publish("ipad", dict(SECOND, host="192.168.2.33"))
        self.assertEqual(self.call(SECOND)[0], 404)
        self.assertFalse(self.contexts.children)
        self.assertEqual(self.call(None)[1]["lan_print"]["printer_serial_sha256"], digest(PRIMARY))
        self.assertFalse(self.primary.lines)

    def test_same_printer_peer_cannot_read_or_settle_another_installations_job(self):
        self.publish("iphone", THIRD, SECOND)
        body = self.review(SECOND)
        self.assertEqual(self.call(SECOND, "lan-prints", body=body)[0], 202)
        path = "lan-prints/" + body["job_id"]
        self.assertEqual(self.call(SECOND, path, device="iphone")[0], 404)
        self.assertNotIn("X-Polyform-Printer-Scope", self.last_headers)
        self.assertEqual(self.call(SECOND, "lan-prints/" + uid())[0], 404)
        self.assertEqual(self.last_headers["X-Polyform-Printer-Scope"], digest(SECOND))
        self.assertEqual(self.call(SECOND, "lan-prints", device="iphone", body=body)[0], 409)
        self.assertEqual(self.call(SECOND, path + "/void", device="iphone", body={})[0], 409)
        self.assertEqual(self.call(SECOND, path + "/acknowledge", device="iphone", body={"checked":True})[0], 404)
        status = self.call(SECOND, device="iphone")[1]
        self.assertNotIn(body["job_id"], json.dumps(status))
        child = self.contexts.children[digest(SECOND)]
        self.publish("ipad")
        child.lan_print.link.ready(body["job_id"])
        self.assertEqual([line["cmd"] for line in child.lan_print.link.lines], ["start"])
        self.publish("ipad", SECOND)
        self.assertEqual(self.call(SECOND, path)[0], 404)
        self.assertEqual(self.call(SECOND, device="iphone")[0], 200)

    def test_expiry_reconnect_revocation_and_new_credential_revision(self):
        self.review(SECOND)
        key = digest(SECOND)
        old = self.contexts.children[key]
        self.sessions["ipad"] = uid()
        self.assertEqual(self.call(SECOND)[0], 404)
        self.publish("ipad", SECOND)
        self.assertEqual(self.call(SECOND)[0], 200)
        clock = self.service.printer_fleet.clock
        self.service.printer_fleet.clock = lambda: clock() + 31
        self.assertEqual(self.call(SECOND)[0], 404)
        self.publish("ipad", SECOND)
        self.assertEqual(self.call(SECOND)[0], 200)
        self.publish("ipad")
        self.publish("ipad", SECOND)
        self.contexts.close()
        self.restart()
        self.assertEqual(self.call(SECOND)[0], 404)
        self.enroll([dict(SECOND, credential_revision=uid())])
        self.assertEqual(self.call(SECOND)[0], 200)
        stale = self.contexts.children[key]
        old_session = stale._native_model_sink.session
        self.enroll([dict(SECOND, credential_revision=uid())])
        proof = self.review(SECOND)
        self.assertNotEqual(proof["feed_review"]["subscription_id"], old_session)
        self.assertIsNot(self.contexts.children[key], stale)
        self.assertTrue(stale.lan_print.link.stopped)
        self.assertTrue(old.lan_print.link.stopped)

    def observe(self, sink, state="IDLE"):
        sink.receive(json.dumps(dict(print=dict(command="push_status", msg=0, printer_type="N1",
                                                gcode_state=state))).encode(),
                     TaskStreamReceipt(sink.session, sink.expected_sha, sink.last_sequence + 1,
                                       time.time(), time.monotonic()))

    def held_print(self, *, printing=False):
        body = self.review(SECOND)
        self.assertEqual(self.call(SECOND, "lan-prints", body=body)[0], 202)
        child = self.contexts.children[digest(SECOND)]
        jobs = child.lan_print
        jobs.link.ready(body["job_id"])
        jobs.handle_event(dict(event="result", job_id=body["job_id"],
                               outcome="sent" if printing else "unknown", err_code=0), 1)
        if printing:
            jobs.handle_event(dict(event="watch", job_id=body["job_id"], state="printing"), 1)
        self.assertTrue(promotion_blocked(self.service.root, digest(SECOND)))
        return child, body

    def test_local_orphan_check_needs_exact_current_offer_terminal_and_absent_owner(self):
        child, body = self.held_print()
        job = body["job_id"]
        self.observe(child._native_model_sink)
        self.assertEqual(self.contexts.recovery.choices(), [])  # Origin still present.
        clock = self.service.printer_fleet.clock
        self.service.printer_fleet.clock = lambda: clock() + 32
        self.publish("iphone", SECOND)
        self.observe(child._native_model_sink, "PAUSE")
        self.assertEqual(self.contexts.recovery.choices(), [])
        self.observe(child._native_model_sink)
        first, = self.contexts.recovery.choices()
        self.assertEqual((first["operation_id"], first["state"]), (job, "uncertain"))
        self.assertFalse(self.contexts.recovery.resolve(dict(first, challenge=uid())))
        self.publish("ipad", SECOND)
        self.assertFalse(self.contexts.recovery.resolve(first))
        self.service.printer_fleet.clock = lambda: clock() + 64
        self.publish("iphone", SECOND)
        self.assertEqual(self.call(None)[0], 200)
        file = self.root / "print-recovery.json"
        response = fleet._read_private_json(file)
        self.assertEqual(response["pending_blocked_printers"], [digest(SECOND)])
        item, = response["operations"]
        self.assertNotEqual(item["challenge"], first["challenge"])
        request = dict(schema_version=1, scope=response["scope"], session_id=response["session_id"],
                       operation=item, checked=True)
        path = self.root / "print-recovery-request.json"
        for invalid in (dict(request, checked=False), dict(request, session_id=uid()), request):
            fleet._write_private_json(path, invalid)
            if invalid is request:
                os.utime(path, (time.time() - 31, time.time() - 31))
            self.assertEqual(self.call(None)[0], 200)
            self.assertFalse(path.exists())
            self.assertFalse(child.lan_print.get(job)["acknowledged"])
        fleet._write_private_json(path, request)
        self.assertEqual(self.call(None)[0], 200)
        response = fleet._read_private_json(file)
        self.assertEqual(response["resolved_challenge"], item["challenge"])
        self.assertFalse(response["operations"])
        self.assertFalse(response["pending_blocked_printers"])
        self.assertFalse(self.contexts.recovery.resolve(item))
        self.assertEqual(child.lan_print.get(job)["state"], "uncertain")
        self.assertTrue(child.lan_print.get(job)["acknowledged"])
        self.assertEqual(self.call(SECOND, "lan-prints/" + job, device="iphone")[0], 404)
        self.assertEqual([c["cmd"] for c in child.lan_print.link.lines], ["start", "send"])

    def test_storage_orphan_cannot_be_settled_until_the_helper_has_finished(self):
        self.review(SECOND)
        key = digest(SECOND)
        child = self.contexts.children[key]
        op = dict(operation_id=uid(), controller_id=self.service.controller_id, session_id=self.service.session_id,
                  printer_serial_sha256=key, kind="store_file", artifact_id=uid(),
                  artifact_sha256="a"*64, artifact_byte_count=50)
        self.assertEqual(self.call(SECOND, "printer-storage/operations", body=op)[0], 201)
        clock = self.service.printer_fleet.clock
        self.service.printer_fleet.clock = lambda: clock() + 31
        self.observe(child._native_model_sink)
        self.assertFalse(self.contexts.recovery.choices())
        child.printer_storage.helper_stopped(1)
        self.assertTrue(promotion_blocked(self.service.root, key))
        self.assertFalse(self.contexts.recovery.choices())  # Idle evidence predates the lost outcome.
        self.observe(child._native_model_sink)
        row, = self.contexts.recovery.choices()
        self.assertEqual(row["kind"], "storage")
        self.assertTrue(self.contexts.recovery.resolve(row))
        self.assertFalse(promotion_blocked(self.service.root, key))
        self.assertTrue(child.printer_storage.get(op["operation_id"])["acknowledged"])
        self.assertEqual(len(child.printer_storage.link.lines), 1)

    def promote_from_older_build(self):
        self.contexts.close()
        self.service.lan_print.close()
        self.service.printer_storage.close()
        self.primary.shutdown()
        self.worker.update(expectedPrinterSerial=SECOND["serial"], reports={"host": SECOND["host"]})
        self.store = fleet.FileStore(self.root / "new-primary.json", b"rotated")
        self.service.configure_fleet(self.store, SECOND["serial"], SECOND["host"], SECOND["name"])
        jobs, self.primary = start_lan_print(self.service, self.worker)
        self.stack.callback(jobs.close)
        self.stack.callback(self.service.printer_storage.close)
        self.stack.callback(self.primary.shutdown)
        self.restart()
        monitor = Monitor(self.service, self.worker)
        self.stack.callback(monitor.close)
        return monitor

    def test_historical_promotion_blocks_new_uuid_until_operator_settles_original(self):
        _, old = self.held_print()
        monitor = self.promote_from_older_build()
        monitor.start()
        new = dict(old, job_id=uid())
        new["feed_review"] = dict(old["feed_review"], subscription_id=monitor.sink.session)
        self.assertEqual(self.call(None, "lan-prints", body=new)[0], 409)
        self.assertFalse(self.primary.lines)
        held, = self.contexts.recovery.choices()
        self.assertTrue(self.contexts.recovery.resolve(held))
        self.assertEqual(self.call(None, "lan-prints", body=new)[0], 202)
        self.assertEqual([item["cmd"] for item in self.primary.lines], ["start"])

    def test_historical_promotion_new_primary_terminal_unlocks_the_matching_ledger(self):
        self.held_print(printing=True)
        monitor = self.promote_from_older_build()
        self.observe(monitor.sink, "RUNNING")
        self.assertTrue(promotion_blocked(self.service.root, digest(SECOND)))
        self.assertFalse(self.service.printer_authorized())
        self.observe(monitor.sink, "FINISH")
        self.assertTrue(self.service.printer_authorized())
        self.assertFalse(promotion_blocked(self.service.root, digest(SECOND)))

    def restart_without_mobile(self):
        self.contexts.close()
        self.service.session_id = uid()
        self.service.configure_fleet(self.store, PRIMARY["serial"], PRIMARY["host"], PRIMARY["name"])
        self.restart()
        self.assertFalse(self.service.printer_fleet.live)

    def test_restart_reopens_only_pending_authorized_children_without_a_mobile_or_replay(self):
        self.enroll([dict(SECOND, credential_revision=uid()), dict(THIRD, credential_revision=uid())])
        self.review(THIRD, "iphone")  # Healthy existing ledger alone must not start a helper.
        _, body = self.held_print()
        self.restart_without_mobile()
        self.assertEqual(set(self.contexts.children), {digest(SECOND)})
        current = self.contexts.children[digest(SECOND)]
        self.assertEqual(current.lan_print.link.lines, [])
        self.assertEqual(self.call(SECOND)[0], 404)
        row, = self.contexts.recovery.choices()
        self.assertEqual(row["operation_id"], body["job_id"])
        self.assertTrue(self.contexts.recovery.resolve(row))
        self.assertEqual(current.lan_print.link.lines, [])
        self.restart_without_mobile()
        self.assertFalse(self.contexts.children)

    def test_restart_fresh_terminal_without_mobile_requires_current_enrollment(self):
        valid = dict(SECOND, credential_revision=uid())
        self.enroll([valid])
        self.held_print(printing=True)
        for records in ([], [SECOND], [dict(valid, host="192.168.2.20")]):
            self.enroll(records)
            self.restart_without_mobile()
            self.assertFalse(self.contexts.children)
            self.assertTrue(promotion_blocked(self.service.root, digest(SECOND)))
        self.enroll([valid])
        self.restart_without_mobile()
        self.assertEqual(set(self.contexts.children), {digest(SECOND)})
        self.assertFalse(promotion_blocked(self.service.root, digest(SECOND)))
        self.assertFalse(self.contexts.children[digest(SECOND)].lan_print.link.lines)

    def test_promotion_to_primary_cannot_replay_a_secondary_uuid(self):
        body = self.review(SECOND)
        self.assertEqual(self.call(SECOND, "lan-prints", body=body)[0], 202)
        self.contexts.close()
        self.contexts._bind(self.service, digest(SECOND))
        self.assertEqual(self.call(None, "lan-prints/" + body["job_id"] + "/void", body={})[0], 409)
        self.assertFalse(self.primary.lines)

    def test_confirmed_start_requires_a_new_full_terminal_for_upgrades_never_marks_job_complete(self):
        body = self.review(SECOND)
        self.assertEqual(self.call(SECOND, "lan-prints", body=body)[0], 202)
        child = self.contexts.children[digest(SECOND)]
        jobs, sink = child.lan_print, child._native_model_sink
        job = body["job_id"]
        jobs.link.ready(job)
        jobs.handle_event(dict(event="result", job_id=job, outcome="sent", err_code=0), 1)
        jobs.handle_event(dict(event="watch", job_id=job, state="printing"), 1)
        self.assertTrue(jobs.awaiting_secondary_terminal())
        self.assertEqual(self.contexts.activity()[0]["state"], "unknown")
        for idx, (kind, state) in enumerate([(1, "IDLE"), (0, "RUNNING"), (0, "FINISH")], 2):
            sink.receive(json.dumps(dict(print=dict(command="push_status", msg=kind, gcode_state=state))).encode(),
                         TaskStreamReceipt(sink.session, digest(SECOND), idx, time.time(), time.monotonic()))
            self.assertEqual(jobs.awaiting_secondary_terminal(), state != "FINISH")
        self.assertEqual(jobs.get(job)["state"], "printing")
        self.contexts.close()
        self.restart()
        self.review(SECOND)
        self.assertFalse(self.contexts.children[digest(SECOND)].lan_print.awaiting_secondary_terminal())

    def test_secondary_monitor_remains_visible_to_update_guard_after_mobile_expiry(self):
        self.review(SECOND)
        child = self.contexts.children[digest(SECOND)]
        sink = child._native_model_sink
        sink.receive(b'{"print":{"command":"push_status","msg":1,"gcode_state":"RUNNING"}}',
                     TaskStreamReceipt(sink.session, digest(SECOND), 2, time.time(), time.monotonic()))
        clock = self.service.printer_fleet.clock
        self.service.printer_fleet.clock = lambda: clock() + 31
        status = self.call(None)[1]
        self.assertEqual(status["secondary_printer_activity"],
                         [dict(printer_serial_sha256=digest(SECOND), state="printing")])
        self.assertFalse(status["printer_fleet"]["devices"])
        self.assertEqual(self.call(SECOND)[0], 404)

    def test_concurrent_owners_have_independent_jobs_and_never_replay_a_lost_reply(self):
        with ThreadPoolExecutor(max_workers=2) as pool:
            a = pool.submit(self.review, SECOND)
            b = pool.submit(self.review, THIRD, "iphone")
            first, second = a.result(), b.result()
        self.assertNotEqual(first["feed_review"]["subscription_id"], second["feed_review"]["subscription_id"])
        self.assertEqual(self.call(SECOND, "lan-prints", body=second)[0], 409)
        self.assertEqual(self.call(SECOND, "lan-prints", body={k:v for k,v in first.items() if k != "feed_review"})[0], 409)
        self.assertEqual(self.call(SECOND, "lan-prints", body=first)[0], 202)
        self.assertEqual(self.call(THIRD, "lan-prints", device="iphone", body=dict(second, job_id=first["job_id"]))[0], 409)
        self.assertEqual(self.call(THIRD, "lan-prints", device="iphone", body=second)[0], 202)
        path = "lan-prints/" + first["job_id"]
        self.assertEqual(self.call(THIRD, path, device="iphone")[0], 404)
        self.assertEqual(self.call(None, path)[0], 404)
        self.assertEqual(self.call(None, path + "/void", body={})[0], 409)
        for member, body in ((SECOND, first), (THIRD, second)):
            child = self.contexts.children[digest(member)]
            helper = child.lan_print.link
            self.assertEqual((helper.host, helper.serial), (member["host"], member["serial"]))
            self.assertIs(child.storage, self.service.storage)
            self.assertEqual(helper.root, self.service.artifacts)
            if member is THIRD:
                self.publish("iphone")  # Removed during upload.
            helper.ready(body["job_id"])
            helper.ready(body["job_id"])
            self.assertEqual([item["cmd"] for item in helper.lines], ["start", "send"] if member is SECOND else ["start"])
        self.contexts.close()
        self.restart()
        self.assertEqual(self.call(SECOND, path)[1]["job"]["state"], "uncertain")
        self.assertEqual(self.call(SECOND, "lan-prints", body=first)[0], 200)
        self.assertEqual(self.call(SECOND, path + "/acknowledge", body={"checked": True})[0], 200)
        self.assertEqual(self.call(SECOND, "lan-prints", body=dict(first, job_id=uid()))[0], 409)
        self.assertFalse(self.contexts.children[digest(SECOND)].lan_print.link.lines)
        self.assertFalse(self.primary.lines)

    def test_scoped_mapping_download_ranges_and_ownership_survive_reconfiguration(self):
        self.assertEqual(self.call(SECOND, "lan-prints/nozzle-mapping", body=dict(request_id=uid(), body={"version": 1}))[0], 200)
        helper = self.contexts.children[digest(SECOND)].lan_print.link
        self.assertEqual(helper.lines[-1]["cmd"], "nozzle_mapping")
        path = "printer-storage/operations"
        identity = dict(controller_id=self.service.controller_id, session_id=self.service.session_id,
                        printer_serial_sha256=digest(SECOND))
        listing = dict(identity, operation_id=uid(), kind="list", directory_entry_id=None)
        self.assertEqual(self.call(SECOND, path, body=dict(listing, printer_serial_sha256=digest(PRIMARY)))[0], 409)
        self.assertEqual(self.call(SECOND, path, body=listing)[0], 201)
        helper.storage(listing, dict(directory=[], entries=[dict(name="part.gcode.3mf", kind="file", size=4,
                       modified_ms=1800000000000)], mode="mlsd", skipped_lines=0))
        code, response = self.call(SECOND, path + "/" + listing["operation_id"])
        self.assertEqual(code, 200)
        entry = response["operation"]["result"]["entries"][0]["entry_id"]
        download = dict(identity, operation_id=uid(), kind="download", entry_id=entry)
        self.assertEqual(self.call(SECOND, path, body=download)[0], 201)
        output = Path(helper.lines[-1]["destination"])
        output.write_bytes(b"part")
        output.chmod(0o600)
        helper.storage(download, dict(size=4, sha256=hashlib.sha256(b"part").hexdigest()))
        content = path + "/" + download["operation_id"] + "/content"
        self.assertEqual(self.call(SECOND, content, headers={"Range": "bytes=1-2"}), (206, b"ar"))
        self.publish("iphone", SECOND, THIRD)
        self.assertEqual(self.call(SECOND, content, device="iphone")[0], 404)
        self.assertEqual(self.call(SECOND, path, device="iphone", body=dict(download, operation_id=uid()))[0], 409)
        self.assertEqual(self.call(SECOND, path, device="iphone", body=download)[0], 409)
        self.assertNotIn(download["operation_id"], str(self.call(SECOND, device="iphone")))
        self.assertEqual(self.call(None, content)[0], 404)
        self.assertEqual(self.call(THIRD, content, device="iphone")[0], 404)
        collision = dict(listing, printer_serial_sha256=digest(THIRD), operation_id=download["operation_id"])
        self.assertEqual(self.call(THIRD, path, device="iphone", body=collision)[0], 409)
        self.enroll([THIRD])
        summary = self.call(None)[1]["printer_fleet"]["printers"]
        self.assertFalse(next(row for row in summary if row["id"] == digest(SECOND))["print_files_enabled"])
        self.assertTrue(helper.stopped)
        self.assertEqual(self.call(SECOND, content)[0], 404)
        self.assertFalse(self.primary.lines)
