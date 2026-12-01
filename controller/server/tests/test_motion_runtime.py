"""Trusted composition tests with original synthetic receipts; no worker input."""
from datetime import datetime, timezone
import json
import struct
import threading
from types import SimpleNamespace
import unittest
import uuid
from unittest.mock import patch

from controller.server.motion_control import MotionError, MotionQualificationBinding
from controller.server.motion_runtime import ACTION_PARAMETERS, MotionRuntime
from controller.server.report_stream import ReportFrameDecoder
from controller.server.task_observation import TaskStreamReceipt


def identifier():
    return str(uuid.uuid4())


class NoInputWorker:
    adapter = "studio"
    motion_control = True

    def __init__(self):
        self.calls = []

    def request(self, *args, **kwargs):
        self.calls.append((args, kwargs))
        raise AssertionError("Read-only runtime must never call a worker")


class MotionRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.wall, self.mono = 1800000000., 100.
        self.serial, self.session = "a" * 64, identifier()
        self.worker = NoInputWorker()
        self.qualification = MotionQualificationBinding(identifier(), "02.08.02.61", 1598, 965,
                                                        frozenset(ACTION_PARAMETERS))
        self.runtime = self.make_runtime()
        self.sink = self.runtime.sink_factory(self.session, self.serial)
        self.sequence = 0

    def make_runtime(self, **changes):
        values=dict(printer_id="synthetic-printer", verified_serial_sha256=self.serial,
            expected_printer_label="Synthetic H2C", selection_generation=2, hardware_generation=4,
            worker=self.worker, qualification=self.qualification, enabled=True,
            wall=lambda:self.wall, monotonic=lambda:self.mono)
        values.update(changes)
        return MotionRuntime(**values)

    def advance(self, amount):
        self.wall += amount; self.mono += amount

    def receive(self, fields=None, *, sink=None, session=None, serial=None, sequence=None, command="push_status"):
        self.sequence += 1
        receipt=TaskStreamReceipt(session or self.session, serial or self.serial, sequence or self.sequence, self.wall, self.mono)
        raw=json.dumps({"print":{"command":command, **(fields or {})}}).encode()
        return (sink or self.sink).receive(raw,receipt)

    def ready(self, **changes):
        self.receive({"gcode_state":"IDLE","home_flag":7,"upgrade_state":{"dis_state":0},**changes})

    def job(self, kind="jog", values=None):
        return {"id":identifier(),"kind":kind,"printer_id":"synthetic-printer",
                "parameters":values or {"axis":"x","distance_mm":1}}

    def test_current_model_evidence_is_bound_and_not_refreshed_by_other_status(self):
        subscription, evidence = self.runtime.model_status()
        self.assertEqual((subscription["session_id"], subscription["printer_serial_sha256"]), (self.session, self.serial))
        self.assertIn("subscribed_at", subscription)
        self.assertIsNone(evidence)
        self.receive({"printer_type": "N10", "gcode_state": "IDLE"})
        _, evidence = self.runtime.model_status()
        self.assertEqual((evidence["session_id"], evidence["printer_serial_sha256"], evidence["printer_type"]),
                         (self.session, self.serial, "N10"))
        observed = evidence["observed_at"]
        self.advance(10); self.receive({"bed_temper": 40})
        self.assertEqual(self.runtime.model_status()[1]["observed_at"], observed)
        self.advance(21); self.assertEqual(self.runtime.model_status()[1]["observed_at"], observed)
        self.sink.disconnect(); self.assertEqual(self.runtime.model_status(), (None, None))
        self.assertEqual(self.worker.calls, [])

    def test_all_official_legacy_product_names_are_carried_only_from_version(self):
        for product in ['Bambu Lab A1', 'Bambu Lab A1 mini', 'Bambu Lab A2L', 'Bambu Lab H2C', 'Bambu Lab H2D', 'Bambu Lab H2D Pro', 'Bambu Lab H2S', 'Bambu Lab P1P', 'Bambu Lab P1S', 'Bambu Lab P2S', 'Bambu Lab X1', 'Bambu Lab X1 Carbon', 'Bambu Lab X1E', 'Bambu Lab X2D']:
            runtime = self.make_runtime(); session = identifier(); sink = runtime.sink_factory(session, self.serial)
            receipt = TaskStreamReceipt(session, self.serial, 1, self.wall, self.mono)
            payload = json.dumps({"info": {"command": "get_version", "module": [{"name": "ota", "product_name": product}]}}).encode()
            sink.receive(payload, receipt)
            sub, evidence = runtime.model_status()
            self.assertEqual(sub["session_id"], session)
            self.assertEqual(evidence["product_name"], product)
            self.assertIsNone(evidence["printer_type"])
            sink.disconnect()
        self.assertEqual(self.worker.calls, [])

    def test_old_stream_cannot_publish_and_ota_cannot_refresh_unknown_code(self):
        self.receive({"printer_type": "FUTURE"}); self.advance(1)
        self.sequence += 1
        receipt = TaskStreamReceipt(self.session, self.serial, self.sequence, self.wall, self.mono)
        self.sink.receive(json.dumps({"info": {"command": "get_version", "module": [{"name": "ota", "product_name": "Bambu Lab H2C"}]}}).encode(), receipt)
        self.assertEqual(self.runtime.model_status()[1]["printer_type"], "FUTURE")
        newer = identifier(); self.runtime.sink_factory(newer, self.serial)
        self.assertIsNone(self.runtime.model_status()[1])
        with self.assertRaises(MotionError): self.receive({"printer_type": "N10"})
        self.assertIsNone(self.runtime.model_status()[1]); self.assertEqual(self.worker.calls, [])

    def test_model_proof_does_not_refresh_after_long_lived_version_reply(self):
        for model in ("O1C2", "FUTURE", "N10"):
            runtime = self.make_runtime(); session = identifier(); sink = runtime.sink_factory(session, self.serial)
            initial = TaskStreamReceipt(session, self.serial, 1, self.wall, self.mono)
            sink.receive(json.dumps({"print": {"command": "push_status", "msg": 0, "printer_type": model}}).encode(), initial)
            original = runtime.model_status()[1]
            self.advance(31)
            version = TaskStreamReceipt(session, self.serial, 2, self.wall, self.mono)
            sink.receive(json.dumps({"info": {"command": "get_version", "module": [{"name": "ota", "product_name": "Bambu Lab H2C"}]}}).encode(), version)
            self.assertEqual(runtime.model_status()[1], original, model)
            sink.disconnect()
        self.assertEqual(self.worker.calls, [])

    def test_h3c_restriction_survives_conflicting_code_reconnect_and_clock_change(self):
        self.receive({"printer_type": "N10", "gcode_state": "IDLE"})
        proof = self.runtime.model_status()[1]
        self.receive({"printer_type": "N1"})
        self.assertEqual(self.runtime.model_status()[1], proof)
        self.assertTrue(self.runtime.model_status()[0]["unqualified_observed"])
        self.wall += 10  # normal wall-clock correction; authenticated session stays current
        self.assertEqual(self.runtime.model_status()[1], proof)
        new_session = identifier()
        replacement = self.runtime.sink_factory(new_session, self.serial)
        sub, evidence = self.runtime.model_status()
        self.assertTrue(sub["unqualified_observed"])
        self.assertIsNone(evidence)
        self.assertEqual(sub["session_id"], new_session)
        replacement.disconnect()
        self.assertEqual(self.worker.calls, [])

    def test_identity_full_report_does_not_require_motion_specific_fields(self):
        self.receive({"printer_type": "O1C2", "gcode_state": "IDLE"})
        self.assertIsNone(self.runtime.status())  # original motion safety guard remains
        subscription, evidence, full_current = self.runtime.model_admission_status()
        self.assertTrue(full_current)
        self.assertEqual(subscription["session_id"], self.session)
        self.assertEqual(evidence["printer_type"], "O1C2")
        self.advance(31)
        self.assertFalse(self.runtime.model_admission_status()[2])
        self.assertEqual(self.worker.calls, [])

    def test_full_baseline_and_new_state_delta_can_remain_current(self):
        self.receive({"printer_type": "O1C2", "gcode_state": "IDLE", "msg": 0})
        self.assertTrue(self.runtime.model_admission_status()[2])
        self.advance(31)
        self.assertFalse(self.runtime.model_admission_status()[2])
        self.receive({"gcode_state": "IDLE", "msg": 1})
        self.assertTrue(self.runtime.model_admission_status()[2])
        newer = identifier(); sink = self.runtime.sink_factory(newer, self.serial)
        self.receive({"gcode_state": "IDLE", "msg": 1}, sink=sink, session=newer)
        self.assertFalse(self.runtime.model_admission_status()[2])
        sink.disconnect()

    def test_default_off_and_unqualified_publish_only_false_actions(self):
        for changes in ({"enabled":False}, {"enabled":False,"qualification":None,"worker":None}):
            runtime=self.make_runtime(**changes);sink=runtime.sink_factory(identifier(),self.serial)
            session=sink._provider.session_id
            self.receive({"gcode_state":"IDLE","home_flag":7,"upgrade_state":{"dis_state":0}},sink=sink,session=session)
            status=runtime.status()
            self.assertEqual(set(status["actions"]),set(ACTION_PARAMETERS))
            self.assertFalse(any(status["actions"].values()));self.assertIsNone(runtime.get_adapter())
            with self.assertRaises(MotionError):runtime.context("jog",{"axis":"x","distance_mm":1})
        self.assertEqual(self.worker.calls,[])

    def test_exact_dto_and_qualified_subset_only_without_worker_calls(self):
        self.qualification=MotionQualificationBinding(identifier(),"02.08.02.61",1598,965,frozenset({"home","xPlus1"}))
        runtime=self.make_runtime();sink=runtime.sink_factory(self.session,self.serial)
        self.receive({"gcode_state":"IDLE","home_flag":7,"upgrade_state":{"dis_state":0}},sink=sink)
        status=runtime.status()
        self.assertEqual(set(status),{"schema_version","printer_id","serial_sha256","adapter_session_id","provider_id",
            "selection_generation","hardware_generation","revision","snapshot_id","observed_at","home_flags","idle","upgrading","actions"})
        self.assertEqual((status["schema_version"],status["adapter_session_id"],status["revision"]),(1,self.session,1))
        self.assertEqual({k for k,v in status["actions"].items() if v},{"home","xPlus1"})
        with self.assertRaises(MotionError):runtime.context("jog",{"axis":"x","distance_mm":-1})
        self.assertEqual(self.worker.calls,[])

    def test_missing_or_stale_home_allows_only_home(self):
        self.receive({"gcode_state":"IDLE","upgrade_state":{"dis_state":0}})
        status=self.runtime.status();self.assertIsNone(status["home_flags"])
        self.assertEqual({k for k,v in status["actions"].items() if v},{"home"})
        self.ready();self.advance(16)
        self.receive({"gcode_state":"IDLE","upgrade_state":{"dis_state":0}})
        status=self.runtime.status();self.assertIsNone(status["home_flags"])
        self.assertEqual({k for k,v in status["actions"].items() if v},{"home"})

    def test_actual_axis_bits_control_jog_eligibility(self):
        self.ready(home_flag=2)
        status=self.runtime.status()
        self.assertEqual({k for k,v in status["actions"].items() if v},{"home","yMinus1","yPlus1","yMinus10","yPlus10"})
        self.assertEqual(self.worker.calls,[])

    def test_get_and_unrelated_packet_do_not_refresh_snapshot_revision_or_timestamp(self):
        self.ready();first=self.runtime.status();self.advance(4)
        self.assertEqual(self.runtime.status(),first)
        self.receive({"nozzle_temper":25})
        self.assertEqual(self.runtime.status(),first)
        self.advance(3);self.receive({"home_flag":7});partial=self.runtime.status()
        self.assertEqual(partial["observed_at"],first["observed_at"])
        self.assertEqual(partial["revision"],first["revision"]+1)
        self.assertNotEqual(partial["snapshot_id"],first["snapshot_id"])
        self.advance(9);self.assertIsNone(self.runtime.status());self.assertIsNone(self.runtime.get_adapter())
        self.assertEqual(self.worker.calls,[])

    def test_busy_and_upgrading_publish_truthfully_with_no_actions(self):
        for state,upgrade,idle,upgrading in [("RUNNING",0,False,False),("IDLE",2,True,True)]:
            self.ready(gcode_state=state,upgrade_state={"dis_state":upgrade})
            status=self.runtime.status();self.assertEqual((status["idle"],status["upgrading"]),(idle,upgrading))
            self.assertFalse(any(status["actions"].values()))
        self.assertEqual(self.worker.calls,[])

    def test_unknown_required_fields_and_stale_receipts_never_become_ready(self):
        self.ready(upgrade_state={"dis_state":999});self.assertIsNone(self.runtime.status())
        self.ready(gcode_state="unknown");self.assertIsNone(self.runtime.status())
        self.ready();self.advance(16)
        with self.assertRaises(MotionError):
            self.sink.receive(b'{"print":{"command":"push_status"}}',TaskStreamReceipt(self.session,self.serial,99,self.wall-16,self.mono-16))
        self.assertIsNone(self.runtime.status())

    def test_reconnect_creates_new_provider_and_rejects_old_queued_binding_before_worker(self):
        self.ready();service=SimpleNamespace(session_id=identifier())
        job=self.job();bound=self.runtime.context_factory(service,job);old=self.runtime.get_adapter();before=self.runtime.status()
        new_session=identifier();new_sink=self.runtime.sink_factory(new_session,self.serial)
        self.receive({"gcode_state":"IDLE","home_flag":7,"upgrade_state":{"dis_state":0}},sink=new_sink,session=new_session)
        after=self.runtime.status();self.assertNotEqual(after["provider_id"],before["provider_id"])
        self.assertNotEqual(after["adapter_session_id"],before["adapter_session_id"])
        self.assertNotEqual(after["snapshot_id"],before["snapshot_id"])
        with self.assertRaises(MotionError):old.reports.context("jog",job["parameters"])
        result=self.runtime.get_adapter().execute_claim(service,job,"synthetic-claim",bound,cancel=threading.Event())
        self.assertEqual((result.state,result.input_possible,result.error),("failed",False,"motion_queued_binding_changed"))
        self.assertEqual(self.worker.calls,[])

    def test_old_disconnect_and_late_delivery_cannot_retire_new_stream(self):
        self.ready();old=self.sink;session=identifier();sink=self.runtime.sink_factory(session,self.serial)
        self.receive({"gcode_state":"IDLE","home_flag":7,"upgrade_state":{"dis_state":0}},sink=sink,session=session)
        expected=self.runtime.status();old.disconnect();self.assertEqual(self.runtime.status(),expected)
        with self.assertRaises(MotionError):self.receive(sink=old)
        self.assertEqual(self.runtime.status(),expected)

    def test_wrong_serial_receipt_or_reused_stream_id_retires_source(self):
        self.ready()
        with self.assertRaises(MotionError):self.receive(serial="b"*64)
        self.assertIsNone(self.runtime.status())
        with self.assertRaises(MotionError):self.runtime.sink_factory(self.session,self.serial)
        self.assertIsNone(self.runtime.status())
        new_session=identifier();sink=self.runtime.sink_factory(new_session,self.serial)
        self.receive({"gcode_state":"IDLE","upgrade_state":{"dis_state":0}},sink=sink,session=new_session)
        with self.assertRaises(MotionError):self.runtime.sink_factory(identifier(),"b"*64)
        self.assertIsNone(self.runtime.status())

    def test_generation_changes_retire_current_source_and_cannot_roll_back(self):
        self.ready();self.runtime.set_generations(selection_generation=3,hardware_generation=5)
        self.assertIsNone(self.runtime.status())
        with self.assertRaises(MotionError):self.receive()
        session=identifier();sink=self.runtime.sink_factory(session,self.serial)
        self.receive({"gcode_state":"IDLE","upgrade_state":{"dis_state":0}},sink=sink,session=session)
        self.assertEqual((self.runtime.status()["selection_generation"],self.runtime.status()["hardware_generation"]),(3,5))
        with self.assertRaises(MotionError):self.runtime.set_generations(selection_generation=2,hardware_generation=5)
        self.assertIsNone(self.runtime.status())

    def test_explicit_qualification_required_and_json_safe_generations(self):
        for changes in ({"qualification":None},{"worker":None},{"qualification":"Synthetic Printer"},
                        {"selection_generation":True},{"hardware_generation":2**53},{"selection_generation":-1}):
            with self.assertRaises(ValueError):self.make_runtime(**changes)
        runtime=self.make_runtime(selection_generation=2**53-1,hardware_generation=2**53-1)
        session=identifier();sink=runtime.sink_factory(session,self.serial)
        self.receive({"gcode_state":"IDLE","upgrade_state":{"dis_state":0}},sink=sink,session=session)
        self.assertEqual(runtime.status()["selection_generation"],2**53-1)
        with self.assertRaises(MotionError):runtime.set_generations(selection_generation=2**53,hardware_generation=2**53-1)
        self.assertIsNone(runtime.status())

    def test_malformed_public_provider_status_retires_instead_of_publishing(self):
        self.ready();provider=self.runtime.get_adapter().reports;bad=provider.status();bad["provider_id"]=identifier()
        with patch.object(provider,"status",return_value=bad):self.assertIsNone(self.runtime.status())
        self.assertIsNone(self.runtime.get_adapter());self.assertEqual(self.worker.calls,[])

    def test_real_frame_decoder_callback_and_eof_retire_provider_without_restamping(self):
        runtime=self.make_runtime();session=identifier()
        decoder=ReportFrameDecoder(self.serial,runtime.sink_factory,wall=lambda:self.wall,monotonic=lambda:self.mono,host_uptime=lambda:self.mono)
        def frame(kind,sequence,payload=b""):
            event=dict(schema_version=1,kind=kind,session_id=session,serial_sha256=self.serial,sequence=sequence,
                       received_at=self.wall,received_monotonic=self.mono)
            metadata=json.dumps(event).encode();body=struct.pack(">I",len(metadata))+metadata+payload
            return struct.pack(">I",len(body))+body
        raw=b'{"print":{"command":"push_status","gcode_state":"IDLE","home_flag":7,"upgrade_state":{"dis_state":0}}}'
        data=frame("subscribed",0)+frame("report",1,raw);original=self.wall;self.advance(.125)
        for offset in range(0,len(data),9):decoder.feed(data[offset:offset+9])
        status=runtime.status();self.assertEqual(status["adapter_session_id"],session)
        self.assertEqual(status["observed_at"],datetime.fromtimestamp(original,timezone.utc).isoformat(timespec="seconds").replace("+00:00","Z"))
        decoder.eof();self.assertIsNone(runtime.status());self.assertIsNone(runtime.get_adapter())
        self.assertEqual(self.worker.calls,[])

    def test_close_is_terminal_and_never_calls_worker(self):
        self.ready();self.runtime.close();self.assertIsNone(self.runtime.status())
        with self.assertRaises(MotionError):self.runtime.sink_factory(identifier(),self.serial)
        with self.assertRaises(MotionError):self.runtime.set_generations(selection_generation=3,hardware_generation=5)
        self.assertEqual(self.worker.calls,[])


if __name__ == "__main__":
    unittest.main()
