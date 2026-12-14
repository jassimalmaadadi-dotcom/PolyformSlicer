"""Synthetic authenticated report source only; no sockets, credentials, or worker."""
import json
import threading
import time
from types import SimpleNamespace
import unittest
import uuid
from controller.server.native_server import NativeReportSink, h2c_topology
from controller.server.task_observation import TaskStreamReceipt

class NativeModelEvidenceTests(unittest.TestCase):
    def test_product_h2c_requires_an_unambiguous_ab_rack_when_holder_is_present(self):
        device = dict(extruder=dict(state=2, info=[dict(id=1), dict(id=0)]),
                      nozzle=dict(info=[dict(id=i, type="HS01", diameter=0.4, stat=0) for i in range(16, 23)]))
        full = dict(command="push_status", msg=0, gcode_state="IDLE", fun="1000000000000000", device=device)
        self.assertTrue(h2c_topology(full))
        for holder in (dict(info=0), dict(stat=0, pos=1, info=1), dict(info2=0), dict(info2="129", stat="0")):
            with self.subTest(holder=holder):
                self.assertTrue(h2c_topology(dict(full, device=dict(device, holder=holder))))
        for holder in (None, [], {}, dict(stat=0), dict(info=1, stat=3), dict(info2=1, stat=False),
                       *(dict(info=value) for value in (None, False, 1.0, -1, 2, "", "1")),
                       *(dict(info=1, info2=value) for value in
                         (None, False, 1.0, -1, 2, 4, 6, 30, 131, 133, "", "+1", " 0", "x", 2**63))):
            with self.subTest(holder=holder):
                self.assertFalse(h2c_topology(dict(full, device=dict(device, holder=holder))))

    def test_h2c_product_requires_two_independently_fresh_receipts_and_no_conflict(self):
        from controller.server.service import ControllerService
        from controller.server.lan_print import H2CProductIdentity
        service = ControllerService.__new__(ControllerService)
        service.lock = threading.RLock()
        service.motion_controls = service.worker = None
        service.model_restrictions = SimpleNamespace(restricted=lambda _: False, remember=lambda _: True)
        service.wall = lambda: time.time() + wall
        service.clock = lambda: time.monotonic() + uptime
        serial = "a" * 64
        ota = dict(name="ota", product_name="Bambu Lab H2C")
        version = dict(info=dict(command="get_version", module=[ota]))
        full = dict(command="push_status", msg=0, gcode_state="IDLE", fun="1000000000000000",
                    device=dict(holder=dict(stat=0, pos=1, info=1), extruder=dict(state=2, info=[dict(id=1), dict(id=0)]),
                                nozzle=dict(info=[dict(id=16, type="HS01", diameter=0.4, stat=0)])))
        for fault in ("version", "inventory", "code", "duplicate", "failed", "product", "delta", "holder", "wall", "firmware"):
            with self.subTest(fault=fault):
                wall = uptime = 0
                session = str(uuid.uuid4())
                sink = NativeReportSink(service, "synthetic", session, serial)
                def send(value):
                    sink.receive(json.dumps(value).encode(), TaskStreamReceipt(
                        session, serial, sink.last_sequence + 1, time.time(), time.monotonic() + uptime))
                def active():
                    return service.lan_feed_identity(serial) == H2CProductIdentity(session, True)
                send(version)
                self.assertFalse(active())
                send(dict(print=full))
                self.assertTrue(active())
                self.assertIsNone(sink.model_status()[1]["printer_type"])
                self.assertIsNone(service.lan_feed_identity("b" * 64))
                if fault == "wall":
                    wall = 31
                elif fault in ("version", "inventory"):
                    uptime = 31
                    send(dict(print=full) if fault == "version" else version)
                    send(dict(print=dict(command="push_status", msg=1, gcode_state="IDLE")))
                elif fault == "firmware":
                    send(dict(print=dict(command="push_status", msg=1, upgrade_state={"consistency_request": True})))
                elif fault == "code":
                    send(dict(print=dict(full, printer_type="O1D")))
                    send(dict(print=full))
                elif fault == "delta":
                    send(dict(print=dict(command="push_status", msg=1, device=dict(nozzle={}))))
                elif fault == "holder":
                    send(dict(print=dict(command="push_status", msg=1, device=dict(holder=dict(stat=1)))))
                else:
                    bad = {"duplicate": dict(module=[ota, ota]), "failed": dict(result="fail"),
                           "product": dict(module=[dict(ota, product_name="Bambu Lab H2D")])}[fault]
                    send(dict(info=dict(version["info"], **bad)))
                    if fault != "failed":
                        send(version)
                self.assertFalse(active())
                sink.disconnect()

    def test_failed_version_is_not_a_sticky_identity_conflict_for_raw_h2c(self):
        from controller.server.service import ControllerService
        service = ControllerService.__new__(ControllerService)
        service.lock = threading.RLock()
        service.clock, service.wall = time.monotonic, time.time
        service.motion_controls = service.worker = None
        service.model_restrictions = SimpleNamespace(restricted=lambda _: False, remember=lambda _: True)
        serial, session = "a" * 64, str(uuid.uuid4())
        sink = NativeReportSink(service, "synthetic", session, serial)
        def send(value):
            sink.receive(json.dumps(value).encode(), TaskStreamReceipt(
                session, serial, sink.last_sequence + 1, time.time(), time.monotonic()))
        version = dict(info=dict(command="get_version", module=[dict(name="ota", product_name="Bambu Lab H2C")]))
        send(dict(print=dict(command="push_status", msg=0, gcode_state="IDLE", printer_type="O1C2")))
        send(version)
        send(dict(info=dict(command="get_version", result="fail")))
        send(version)
        self.assertEqual(service.lan_feed_identity(serial), (session, "O1C2"))
        send(dict(print=dict(command="push_status", msg=1, upgrade_state={"dis_state": 2})))
        self.assertIsNone(service.lan_feed_identity(serial))
        send(dict(print=dict(command="push_status", msg=1, upgrade_state={"progress": 80})))
        self.assertIsNone(service.lan_feed_identity(serial))
        send(dict(print=dict(command="push_status", msg=0, gcode_state="IDLE", printer_type="O1C2",
                             upgrade_state={"status": "UPGRADE_SUCCESS"})))
        self.assertEqual(service.lan_feed_identity(serial), (session, "O1C2"))
        send(dict(info=dict(command="get_version", module=[dict(name="ota", product_name="Bambu Lab H2D")])))
        send(version)
        self.assertNotEqual(service.lan_feed_identity(serial), (session, "O1C2"))
        sink.disconnect()

    def test_rack_proof_is_scoped_to_current_serial_full_report_and_subscription(self):
        from controller.server.service import ControllerService
        service = ControllerService.__new__(ControllerService)
        service.lock = threading.RLock(); service.wall = time.time
        offset = 0
        service.clock = lambda: time.monotonic() + offset
        service.motion_controls = None; service.worker = None
        service.model_restrictions = SimpleNamespace(restricted=lambda _: True, remember=lambda _: True, failed=False)
        serial = 'a' * 64
        for code, model in (("N10", "Bambu Lab H3C"), ("N11-V2", "Bambu Lab P3C")):
            with self.subTest(code=code):
                session = str(uuid.uuid4())
                sink = NativeReportSink(service, 'synthetic', session, serial)
                def report(sequence, **fields):
                    sink.receive(json.dumps({"print": {"command": "push_status", "gcode_state": "IDLE", **fields}}).encode(),
                                 TaskStreamReceipt(session, serial, sequence, time.time(), time.monotonic()))
                sink.receive(json.dumps({"info": {"command": "get_version", "module": [
                    {"name": "ota", "product_name": model}]}}).encode(),
                    TaskStreamReceipt(session, serial, 1, time.time(), time.monotonic()))
                self.assertIsNone(service.lan_rack_printer_model(serial))
                report(2, msg=1, printer_type=code)
                self.assertIsNone(service.lan_rack_printer_model(serial))
                report(3, msg=0, printer_type=code)
                self.assertEqual(service.lan_rack_printer_model(serial), model)
                subscription, evidence = sink.model_status()
                self.assertTrue(subscription["unqualified_observed"])
                self.assertEqual(evidence["printer_type"], code)
                self.assertIsNone(service.lan_rack_printer_model("b" * 64))
                self.assertIsNotNone(service.model_write_block(serial))
                offset = 31
                report(4, msg=1)
                self.assertIsNone(service.lan_rack_printer_model(serial))
                offset = 0
                report(5, msg=0, printer_type=code)
                self.assertEqual(service.lan_rack_printer_model(serial), model)
                report(6, msg=1, printer_type="O1C2")
                report(7, msg=0, printer_type=code)
                self.assertIsNone(service.lan_rack_printer_model(serial))
                sink.disconnect()
                self.assertIsNone(service.lan_rack_printer_model(serial))

    def test_new_session_version_cannot_use_old_session_printer_status(self):
        from controller.server.service import ControllerService
        service = ControllerService.__new__(ControllerService)
        service.lock = threading.RLock(); service.clock = time.monotonic; service.wall = time.time
        service.motion_controls = None; service.worker = None
        service.model_restrictions = SimpleNamespace(restricted=lambda _: False, remember=lambda _: True)
        serial = 'b' * 64; old_id = str(uuid.uuid4())
        old = NativeReportSink(service, 'synthetic', old_id, serial)
        old.receive(b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}',
                    TaskStreamReceipt(old_id, serial, 1, time.time(), time.monotonic()))
        new_id = str(uuid.uuid4()); current = NativeReportSink(service, 'synthetic', new_id, serial)
        current.receive(b'{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab H2C"}]}}',
                        TaskStreamReceipt(new_id, serial, 1, time.time(), time.monotonic()))
        self.assertIsNotNone(service.model_write_block(serial))
        current.receive(b'{"print":{"command":"push_status","msg":1,"gcode_state":"IDLE"}}',
                        TaskStreamReceipt(new_id, serial, 2, time.time(), time.monotonic()))
        self.assertIsNotNone(service.model_write_block(serial))
        current.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}',
                        TaskStreamReceipt(new_id, serial, 3, time.time(), time.monotonic()))
        self.assertIsNone(service.model_write_block(serial))
        current.disconnect()

    def test_non_status_reply_and_invalid_msg_cannot_refresh_current_state(self):
        service = SimpleNamespace(lock=threading.RLock(), clock=time.monotonic, worker=None)
        session, serial = str(uuid.uuid4()), 'c'*64
        sink = NativeReportSink(service, 'synthetic', session, serial)
        sink.receive(b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}',
                     TaskStreamReceipt(session, serial, 1, time.time(), time.monotonic()))
        original = service.worker
        for sequence, payload in enumerate((b'{"print":{"command":"set_bed_temp","gcode_state":"IDLE"}}',
                                             b'{"print":{"command":"push_status","msg":7,"gcode_state":"IDLE"}}',
                                             b'{"print":{"command":"push_status","msg":0,"result":"success","gcode_state":"IDLE"}}'), 2):
            sink.receive(payload, TaskStreamReceipt(session, serial, sequence, time.time(), time.monotonic()))
            self.assertIs(service.worker, original)
        sink.disconnect()

    def test_h3c_restriction_survives_service_restart_and_conflicting_code(self):
        import os, tempfile
        from controller.server.model_restrictions import ModelRestrictions
        with tempfile.TemporaryDirectory() as root:
            os.chmod(root, 0o700)
            registry = ModelRestrictions(root)
            service = SimpleNamespace(lock=threading.RLock(), clock=time.monotonic, worker=None, model_restrictions=registry)
            serial = 'd' * 64; session = str(uuid.uuid4())
            old = NativeReportSink(service, 'synthetic', session, serial)
            old.receive(b'{"print":{"command":"push_status","msg":0,"printer_type":"N10","gcode_state":"IDLE"}}',
                        TaskStreamReceipt(session, serial, 1, time.time(), time.monotonic()))
            old.disconnect(); registry.close()
            registry = ModelRestrictions(root)
            service = SimpleNamespace(lock=threading.RLock(), clock=time.monotonic, worker=None, model_restrictions=registry)
            session = str(uuid.uuid4()); current = NativeReportSink(service, 'synthetic', session, serial)
            current.receive(b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}',
                            TaskStreamReceipt(session, serial, 1, time.time(), time.monotonic()))
            self.assertTrue(current.model_status()[0]['unqualified_observed'])
            current.disconnect(); registry.close()

    def test_status_subscription_identity_reconnect_and_retired_callback(self):
        service = SimpleNamespace(lock=threading.RLock(), clock=time.monotonic, worker=None)
        session, serial = str(uuid.uuid4()), 'a'*64
        sink = NativeReportSink(service, 'synthetic', session, serial)
        receipt = TaskStreamReceipt(session, serial, 1, time.time(), time.monotonic())
        sink.receive(json.dumps({'print': {'command': 'push_status', 'msg': 0, 'printer_type': 'N10', 'gcode_state': 'IDLE'}}).encode(), receipt)
        subscription, evidence = sink.model_status()
        self.assertEqual((subscription['session_id'], subscription['printer_serial_sha256']), (session, serial))
        self.assertIn('subscribed_at', subscription)
        self.assertEqual(evidence['printer_type'], 'N10')
        self.assertEqual(evidence['session_id'], session)
        original = evidence['observed_at']
        receipt = TaskStreamReceipt(session, serial, 2, time.time(), time.monotonic())
        sink.receive(b'{"print":{"command":"push_status","msg":1,"bed_temper":40}}', receipt)
        self.assertEqual(sink.model_status()[1]['observed_at'], original)
        next_session = str(uuid.uuid4())
        newer = NativeReportSink(service, 'synthetic', next_session, serial)
        sink.disconnect()
        self.assertEqual(newer.model_status()[0]['session_id'], next_session)
        self.assertIsNone(newer.model_status()[1])
        self.assertIs(service._native_model_sink, newer)
        with self.assertRaises(Exception):
            sink.receive(b'{}', TaskStreamReceipt(session, serial, 3, time.time(), time.monotonic()))
        self.assertIsNone(newer.model_status()[1])
        newer.disconnect()
