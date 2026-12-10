"""Synthetic authenticated report source only; no sockets, credentials, or worker."""
import json
import threading
import time
from types import SimpleNamespace
import unittest
import uuid
from controller.server.native_server import NativeReportSink
from controller.server.task_observation import TaskStreamReceipt

class NativeModelEvidenceTests(unittest.TestCase):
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
