"""Private pipe + real provider tests; fake child, no printer/network/keychain."""
import hashlib
import json
import os
from pathlib import Path
import stat
import struct
import tempfile
import threading
import time
import unittest
import uuid

from controller.server.report_stream import ReportFrameDecoder, ReportStreamError, MacReportSubscriber, MAX_FRAME
from controller.server.motion_control import MotionReportProvider, MotionError


class Sink:
    def __init__(self):
        self.received, self.closed = [], False
    def receive(self, payload, receipt):
        self.received.append((payload, receipt))
    def disconnect(self):
        self.closed = True


class FrameTests(unittest.TestCase):
    def setUp(self):
        self.wall, self.mono = 1800000000., 100.
        self.serial, self.session = "a" * 64, str(uuid.uuid4())
        self.sinks = []
        def factory(session, serial):
            self.assertEqual((session, serial), (self.session, self.serial))
            sink = Sink(); self.sinks.append(sink); return sink
        self.decoder = ReportFrameDecoder(self.serial, factory, wall=lambda:self.wall, monotonic=lambda:self.mono,host_uptime=lambda:self.mono)

    def frame(self, kind="report", sequence=1, payload=b'{"print":{"command":"push_status"}}', **changes):
        metadata = dict(schema_version=1,kind=kind,session_id=self.session,serial_sha256=self.serial,
                        sequence=sequence,received_at=self.wall,received_monotonic=self.mono)
        metadata.update(changes)
        encoded = json.dumps(metadata).encode()
        body = struct.pack(">I",len(encoded)) + encoded + payload
        return struct.pack(">I",len(body)) + body

    def subscribe(self):
        self.decoder.feed(self.frame("subscribed",0,b""))

    def test_fragmented_and_coalesced_frames_keep_original_bytes_and_clocks(self):
        stream = self.frame("subscribed",0,b"") + self.frame(payload=b'{"print":{"job_id":9223372036854775807}}')
        self.wall += .125; self.mono += .125
        for offset in range(0,len(stream),7):self.decoder.feed(stream[offset:offset+7])
        raw, receipt = self.sinks[0].received[0]
        self.assertIn(b'9223372036854775807',raw)
        self.assertEqual(receipt.received_uptime,100.)
        self.assertEqual(receipt.received_at,1800000000.)
        self.decoder.eof();self.assertTrue(self.sinks[0].closed)

    def test_distinct_process_clock_origins_preserve_original_age(self):
        self.decoder.host_clock = lambda: 5000.
        self.decoder.feed(self.frame("subscribed",0,b"",received_at=self.wall-.5,received_monotonic=4999.5))
        self.decoder.feed(self.frame(received_at=self.wall-.5,received_monotonic=4999.5))
        receipt = self.sinks[0].received[0][1]
        self.assertEqual(receipt.received_uptime,99.5)
        self.assertEqual(receipt.received_at,self.wall-.5)

    def test_no_report_before_subscription_or_second_subscription(self):
        with self.assertRaises(ReportStreamError):self.decoder.feed(self.frame())
        self.assertFalse(self.sinks)
        self.setUp();self.subscribe()
        with self.assertRaises(ReportStreamError):self.subscribe()
        self.assertTrue(self.sinks[0].closed)

    def test_wrong_serial_session_and_replayed_sequence_close_source(self):
        for changed in ({"serial_sha256":"b"*64},{"session_id":str(uuid.uuid4())},{"sequence":0}):
            self.setUp();self.subscribe()
            with self.subTest(changed=changed),self.assertRaises(ReportStreamError):self.decoder.feed(self.frame(**changed))
            self.assertTrue(self.sinks[0].closed)
        self.setUp();self.subscribe();self.decoder.feed(self.frame())
        with self.assertRaises(ReportStreamError):self.decoder.feed(self.frame())

    def test_stale_future_incoherent_and_nonfinite_clocks_reject(self):
        for changed in ({"received_at":self.wall-6,"received_monotonic":94},
                        {"received_at":self.wall+1},{"received_monotonic":float('nan')},
                        {"received_at":self.wall-2}):
            self.setUp();self.subscribe()
            with self.subTest(changed=changed),self.assertRaises(ReportStreamError):self.decoder.feed(self.frame(**changed))
            self.assertFalse(self.sinks[0].received)

    def test_terminal_frames_retire_and_reject_appended_output(self):
        self.subscribe();self.decoder.feed(self.frame("disconnected",1,b""))
        self.assertTrue(self.sinks[0].closed)
        with self.assertRaises(ReportStreamError):self.decoder.feed(self.frame(sequence=2))
        self.setUp();self.subscribe()
        with self.assertRaises(ReportStreamError):self.decoder.feed(self.frame("disconnected",1,b"")+b'extra')

    def test_limits_truncation_duplicate_keys_and_unknown_codes(self):
        for bad in (struct.pack('>I',MAX_FRAME+1),struct.pack('>II',8,999)+b'xxxx',
                    self.frame("error",0,b"",code="arbitrary_secret_text"), self.frame(extra="untrusted")):
            self.setUp()
            with self.assertRaises(ReportStreamError):self.decoder.feed(bad)
        self.setUp();self.decoder.feed(b'\x00\x00')
        with self.assertRaises(ReportStreamError):self.decoder.eof()
        self.setUp()
        m=b'{"schema_version":1,"schema_version":1}'
        with self.assertRaises(ReportStreamError):self.decoder.feed(struct.pack('>II',len(m)+4,len(m))+m)

    def test_pre_subscription_error_has_no_sink(self):
        self.decoder.feed(self.frame("error",0,b"",code="credential_unavailable"))
        self.assertEqual(self.decoder.reason,"report_credential_unavailable");self.assertFalse(self.sinks)

    def test_consumer_valueerror_is_classified_without_leaking_report_or_exception(self):
        self.subscribe()
        def reject(*unused): raise ValueError("private report content must not escape")
        self.sinks[0].receive = reject
        with self.assertRaisesRegex(ReportStreamError, "^report_stream_consumer_failed$"):
            self.decoder.feed(self.frame())
        self.assertEqual(self.decoder.reason, "report_stream_consumer_failed")
        self.assertTrue(self.sinks[0].closed)

    def test_real_runtime_retirement_has_a_distinct_reconnect_reason(self):
        from controller.server.motion_runtime import MotionRuntime
        runtime = MotionRuntime(printer_id="synthetic", verified_serial_sha256=self.serial,
            expected_printer_label="Synthetic", selection_generation=0, hardware_generation=0,
            wall=lambda:self.wall, monotonic=lambda:self.mono)
        decoder = ReportFrameDecoder(self.serial, runtime.sink_factory, wall=lambda:self.wall,
            monotonic=lambda:self.mono, host_uptime=lambda:self.mono)
        decoder.feed(self.frame("subscribed", 0, b""))
        # ControllerService.update_worker retires a stream when the independently
        # observed selection is lost/changed. The next report must not revive it.
        runtime.retire()
        with self.assertRaisesRegex(ReportStreamError, "^report_motion_runtime_session_retired$"):
            decoder.feed(self.frame())
        self.assertIsNone(runtime.status())
        with self.assertRaises(ReportStreamError): decoder.feed(self.frame(sequence=2))

    def test_known_motion_validation_errors_are_fixed_and_unknown_codes_are_hidden(self):
        for code in ("motion_report_invalid", "motion_report_replayed", "private-error-text"):
            with self.subTest(code=code):
                self.setUp(); self.subscribe()
                def reject(*unused): raise MotionError(code)
                self.sinks[0].receive = reject
                expected = "report_stream_consumer_failed" if code.startswith("private") else "report_" + code
                with self.assertRaisesRegex(ReportStreamError, "^" + expected + "$"):
                    self.decoder.feed(self.frame())
                self.assertTrue(self.sinks[0].closed)

    def test_signed_full_status_frame_reaches_provider_without_restamping_or_homing_grant(self):
        providers=[]
        def factory(session,serial):
            provider=MotionReportProvider(printer_id="synthetic",verified_serial_sha256=serial,session_id=session,
                selection_generation=1,hardware_generation=1,wall=lambda:self.wall,monotonic=lambda:self.mono)
            providers.append(provider);return provider
        self.decoder=ReportFrameDecoder(self.serial,factory,wall=lambda:self.wall,monotonic=lambda:self.mono,host_uptime=lambda:self.mono)
        self.subscribe()
        raw=json.dumps({"print":{"command":"push_status","msg":0,"home_flag":-1066969960,
            "gcode_state":"IDLE","upgrade_state":{"dis_state":0}}}).encode()
        self.decoder.feed(self.frame(payload=raw))
        self.assertEqual(providers[0].status()["home_flags"],0)
        self.assertEqual(providers[0]._fields["homeFlag"][1].received_at,self.wall)
        self.assertEqual(providers[0]._fields["homeFlag"][1].received_uptime,self.mono)
        with self.assertRaisesRegex(MotionError,"motion_home_unverified"):
            providers[0].context("jog",{"axis":"x","distance_mm":1})
        self.assertTrue(self.decoder.subscribed)

    def test_real_motion_provider_receives_original_report_and_expires_unrelated_fields(self):
        providers=[]
        def factory(session,serial):
            p=MotionReportProvider(printer_id="synthetic",verified_serial_sha256=serial,session_id=session,
               selection_generation=1,hardware_generation=1,wall=lambda:self.wall,monotonic=lambda:self.mono)
            providers.append(p);return p
        self.decoder=ReportFrameDecoder(self.serial,factory,wall=lambda:self.wall,monotonic=lambda:self.mono,host_uptime=lambda:self.mono)
        self.subscribe()
        raw=json.dumps({"print":{"command":"push_status","msg":0,"home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}}}).encode()
        self.decoder.feed(self.frame(payload=raw))
        context=providers[0].context("home",{"axes":["x","y","z"]})
        self.assertEqual(context['homeFlag'],7)
        self.wall+=16;self.mono+=16
        self.decoder.feed(self.frame(sequence=2,payload=b'{"print":{"command":"push_status","bed_temper":25}}'))
        with self.assertRaises(MotionError):providers[0].context("home",{"axes":["x","y","z"]})
        self.decoder.eof()
        with self.assertRaises(MotionError):providers[0].context("home",{"axes":["x","y","z"]})

    def test_command_echo_cannot_become_motion_state(self):
        p=MotionReportProvider(printer_id="synthetic",verified_serial_sha256=self.serial,session_id=self.session,
            selection_generation=1,hardware_generation=1,wall=lambda:self.wall,monotonic=lambda:self.mono)
        from controller.server.task_observation import TaskStreamReceipt
        for kind in ("ams_filament_setting","unknown"):
            p.receive(json.dumps({"print":{"command":kind,"home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}}}).encode(),
                TaskStreamReceipt(self.session,self.serial,1 if kind=='ams_filament_setting' else 2,self.wall,self.mono))
        with self.assertRaises(MotionError):p.context("home",{"axes":["x","y","z"]})


class ProcessTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.root=Path(self.temp.name).resolve()
        self.child=self.root/'reader';self.sinks=[]
        self.cancel=threading.Event()
    def tearDown(self):self.temp.cleanup()
    def factory(self,session,serial):
        sink=Sink();self.sinks.append(sink);return sink
    def program(self,tail=""):
        source='''#!/usr/bin/python3
import os,sys,json,time,struct,hashlib,uuid
args=dict(zip(sys.argv[1::2],sys.argv[2::2]))
config=json.load(os.fdopen(int(args['--config-fd'])))
fd=int(args['--report-fd']);session=str(uuid.uuid4())
assert 'secret-fixture' not in str(sys.argv)
if config['credential_source']=='pipe':
 assert os.read(int(args['--credential-fd']),129)==b'secret-fixture'
def send(kind,seq,payload=b'',**extra):
 m=dict(schema_version=1,kind=kind,session_id=session,serial_sha256=hashlib.sha256(config['serial'].encode()).hexdigest(),sequence=seq,received_at=time.time(),received_monotonic=time.clock_gettime(time.CLOCK_UPTIME_RAW));m.update(extra)
 b=json.dumps(m).encode();data=struct.pack('>I',len(b))+b+payload
 os.write(fd,struct.pack('>I',len(data))+data)
send('subscribed',0)
send('report',1,b'{"print":{"command":"push_status","home_flag":7}}')
'''+tail
        self.child.write_text(source);self.child.chmod(0o700)
        return hashlib.sha256(source.encode()).hexdigest()
    def subscriber(self,**changes):
        digest=self.program(changes.pop('tail',"send('disconnected',2)\n"))
        return MacReportSubscriber(self.child,digest,host='192.168.1.9',serial='SYNTHETIC12345',enabled=True,**changes)
    def test_real_private_pipes_use_original_data_and_cleanup_on_eof(self):
        s=self.subscriber()
        self.assertEqual(s.run_once(self.factory,cancel=self.cancel),'report_disconnected')
        self.assertEqual(len(self.sinks[0].received),1);self.assertTrue(self.sinks[0].closed)
    def test_secret_only_in_private_pipe_not_arguments(self):
        s=self.subscriber(credential_source='pipe')
        self.assertEqual(s.run_once(self.factory,cancel=self.cancel,credential=b'secret-fixture'),'report_disconnected')
    def test_default_disabled_precancel_and_hash_change_launch_nothing(self):
        digest=self.program()
        off=MacReportSubscriber(self.child,digest,host='192.168.1.9',serial='SYNTHETIC12345')
        with self.assertRaisesRegex(ReportStreamError,'disabled'):off.run_once(self.factory,cancel=self.cancel)
        s=self.subscriber();self.cancel.set()
        with self.assertRaisesRegex(ReportStreamError,'cancelled'):s.run_once(self.factory,cancel=self.cancel)
        self.cancel.clear();self.child.write_text('changed')
        with self.assertRaisesRegex(ReportStreamError,'unqualified'):s.run_once(self.factory,cancel=self.cancel)
        self.assertFalse(self.sinks)
    def test_refresh_configuration_is_optional_bounded_and_not_a_publish_interface(self):
        self.assertNotIn("status_refresh_seconds", self.subscriber().configuration)
        s=self.subscriber(request_initial_status=True,status_refresh_seconds=10)
        self.assertEqual(s.configuration["status_refresh_seconds"],10)
        self.assertEqual(self.subscriber(request_initial_status=True,status_refresh_seconds=3).configuration["status_refresh_seconds"],3)
        for value in (2,301,True,10.0,"10"):
            with self.assertRaisesRegex(ReportStreamError,'report_refresh_invalid'):
                self.subscriber(request_initial_status=True,status_refresh_seconds=value)
        with self.assertRaisesRegex(ReportStreamError,'report_refresh_invalid'):
            self.subscriber(status_refresh_seconds=10)
    def test_config_copy_cannot_change_target(self):
        s=self.subscriber();config=s.configuration;config['serial']='OTHER';config['enabled']=False
        s.run_once(self.factory,cancel=self.cancel)
        self.assertEqual(self.sinks[0].received[0][1].serial_sha256,hashlib.sha256(b'SYNTHETIC12345').hexdigest())
    def test_cancellation_retires_source_and_reaps_owned_child(self):
        pidfile=self.root/'child.pid'
        s=self.subscriber(tail="time.sleep(60)\n")
        source=self.child.read_text().replace("send('subscribed',0)",f"open({str(pidfile)!r},'w').write(str(os.getpid()))\nsend('subscribed',0)")
        self.child.write_text(source);s.expected_hash=hashlib.sha256(source.encode()).hexdigest()
        def factory(session,serial):
            sink=self.factory(session,serial)
            original=sink.receive
            def receive(payload,receipt):
                original(payload,receipt);self.cancel.set()
            sink.receive=receive;return sink
        with self.assertRaisesRegex(ReportStreamError,'cancelled'):s.run_once(factory,cancel=self.cancel)
        self.assertTrue(self.sinks[0].closed)
        with self.assertRaises(ProcessLookupError):os.kill(int(pidfile.read_text()),0)
    def test_malformed_and_truncated_output_retire_source(self):
        for tail in ("os.write(fd,b'\\x00\\x00')\n", "os.write(fd,b'not a frame')\n"):
            self.sinks=[];s=self.subscriber(tail=tail)
            with self.assertRaises(ReportStreamError):s.run_once(self.factory,cancel=self.cancel)
            self.assertTrue(self.sinks[0].closed)

if __name__=='__main__':unittest.main()
