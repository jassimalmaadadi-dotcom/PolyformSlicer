"""Report-only startup with local synthetic helpers; no network or credentials."""
import errno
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
from unittest.mock import Mock, patch
import uuid

from controller.server import motion_startup, supervised_server
from controller.server.motion_control import MotionError
from controller.server.motion_startup import MotionStartupError, ReportOnlyMotionStartup, report_options
from controller.server.report_stream import ReportStreamError
from controller.server.service import ControllerError, ControllerService, utc
from controller.server.supervisor import SupervisorError
from controller.server.task_observation import TaskStreamReceipt


class MotionStartupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.reader = self.root / "synthetic-reader"
        self.stop = threading.Event()
        from controller.server.model_restrictions import ModelRestrictions
        restrictions = ModelRestrictions(self.root)
        self.addCleanup(restrictions.close)
        self.service = SimpleNamespace(motion_controls=None, wall=time.time, clock=time.monotonic,
                                       model_restrictions=restrictions)
        self.worker = {"executable": "/synthetic/worker", "application": "/synthetic/Connect.app",
            "executable_sha256": "a" * 64, "printer_id": "synthetic-printer", "printer_label": "Synthetic H2C",
            "adapter": "connect", "expectedPrinterSerial": "SYNTHETIC12345"}
        self.diagnostics = []

    def options(self):
        return {"enabled": True, "executable": str(self.reader), "executable_sha256": "a" * 64,
                "host": "192.168.1.9", "request_initial_status": False}

    def enabled(self):
        return {**self.worker, "reports": self.options()}

    def config(self, value):
        path = self.root / "worker.json"
        path.write_text(json.dumps(value)); path.chmod(0o600)
        return path

    def manager(self, worker=None, **kwargs):
        manager = ReportOnlyMotionStartup(self.service, worker or self.enabled(), self.stop,
            diagnostic=self.diagnostics.append, **kwargs)
        self.addCleanup(manager.shutdown)
        return manager

    def test_existing_and_explicitly_disabled_config_launch_nothing(self):
        for extra in ({}, {"reports": {"enabled": False}}, {"motion": {"enabled": False}}):
            worker = {**self.worker, **extra}
            self.assertEqual(supervised_server.load_worker_config(self.config(worker)), worker)
            subscriber, runtime, thread = Mock(), Mock(), Mock()
            manager = ReportOnlyMotionStartup(self.service, worker, self.stop,
                subscriber_factory=subscriber, runtime_factory=runtime, thread_factory=thread)
            manager.start()
            subscriber.assert_not_called(); runtime.assert_not_called(); thread.assert_not_called()
            self.assertIsNone(self.service.motion_controls)

    def test_enabled_config_binds_only_existing_serial_and_own_keychain(self):
        subscriber = Mock()
        manager = self.manager(subscriber_factory=subscriber)
        args, values = subscriber.call_args
        self.assertEqual(args, (str(self.reader), "a" * 64))
        self.assertEqual(values, {"host": "192.168.1.9", "serial": "SYNTHETIC12345", "enabled": True,
            "request_initial_status": False, "credential_source": "keychain"})
        self.assertFalse(manager.runtime.enabled)
        self.assertIsNone(manager.runtime.worker)
        self.assertIsNone(manager.runtime.qualification)
        self.assertIsNone(manager.runtime.get_adapter())

    def test_explicit_bounded_status_refresh_is_passed_to_real_subscriber_config(self):
        for interval in (3, 10, 300):
            worker = self.enabled(); worker["reports"].update(request_initial_status=True, status_refresh_seconds=interval)
            self.assertEqual(report_options(worker)["status_refresh_seconds"], interval)
        worker = self.enabled(); worker["reports"].update(request_initial_status=True, status_refresh_seconds=10)
        manager = self.manager(worker)
        self.assertEqual(manager.subscriber.configuration["status_refresh_seconds"], 10)
        for changed in (2, 301, True, 3.0, None):
            worker["reports"]["status_refresh_seconds"] = changed
            with self.assertRaises(MotionStartupError): report_options(worker)
        worker["reports"].update(status_refresh_seconds=10, request_initial_status=False)
        with self.assertRaises(MotionStartupError): report_options(worker)

    def test_motion_input_enablement_requires_explicit_complete_pinned_configuration(self):
        value = {**self.enabled(), "motion": {"enabled": True}}
        with self.assertRaisesRegex(MotionStartupError, "invalid_motion_configuration"):
            report_options(value)
        with self.assertRaises(SupervisorError):
            supervised_server.load_worker_config(self.config(value))

    def motion_config(self):
        qualification = self.root / "synthetic-qualification.json"
        qualification.write_text(json.dumps({"schemaVersion": 1, "qualificationID": str(uuid.uuid4()),
            "approvedForInput": True, "applicationVersion": "02.08.02.61", "windowWidth": 1598,
            "windowHeight": 965, "targets": [{"key": "xPlus1"}],
            "serialNavigation": {key: {} for key in ("updateBounds", "updatePoint", "statusBounds", "statusPoint", "serialBounds")}}))
        qualification.chmod(0o600)
        state = self.root / "motion-state"; state.mkdir(mode=0o700, exist_ok=True)
        app = self.root / "Studio.app"; app.mkdir(exist_ok=True)
        worker = self.enabled()
        worker["motion"] = {"enabled": True, "application": str(app), "qualification_path": str(qualification),
            "qualification_sha256": hashlib.sha256(qualification.read_bytes()).hexdigest(), "state_root": str(state)}
        return worker

    def test_enabled_motion_uses_actual_pinned_metadata_and_existing_serial(self):
        # This fake worker tests startup metadata binding. Genuine Swift worker
        # still independently validates the complete pixel/navigation schema.
        worker = self.motion_config()
        auxiliary = Mock(adapter="studio", motion_control=True)
        factory = Mock(return_value=auxiliary)
        manager = self.manager(worker, worker_factory=factory, subscriber_factory=Mock())
        self.assertTrue(manager.runtime.enabled)
        self.assertEqual(manager.runtime.qualification.targets, frozenset({"xPlus1"}))
        self.assertEqual(factory.call_args.kwargs, {"adapter": "studio", "motion_control": True,
            "motion_qualification_path": worker["motion"]["qualification_path"],
            "motion_state_root": worker["motion"]["state_root"],
            "motion_qualification_sha256": worker["motion"]["qualification_sha256"],
            "motion_printer_serial": "SYNTHETIC12345"})
        self.assertEqual(factory.call_args.args[:1], (self.worker["executable"],))
        self.assertEqual(factory.call_args.args[2], self.worker["executable_sha256"])
        auxiliary.request.assert_not_called()
        self.assertIsNone(manager.runtime.status())

    def test_motion_qualification_changed_public_symlink_or_not_approved_rejects_before_worker(self):
        for mode in ("hash", "public", "symlink", "unapproved", "no_serial_proof"):
            self.service.motion_controls = None
            worker = self.motion_config(); path = Path(worker["motion"]["qualification_path"])
            if mode == "hash": path.write_text("changed")
            elif mode == "public": path.chmod(0o644)
            elif mode == "symlink":
                link = self.root / "qualification-link"; link.symlink_to(path)
                worker["motion"]["qualification_path"] = str(link)
            else:
                value = json.loads(path.read_text())
                if mode == "unapproved": value["approvedForInput"] = False
                else: del value["serialNavigation"]
                path.write_text(json.dumps(value))
                worker["motion"]["qualification_sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
            factory = Mock()
            with self.assertRaisesRegex(MotionStartupError, "qualification_unavailable"):
                self.manager(worker, worker_factory=factory, subscriber_factory=Mock())
            factory.assert_not_called()
            self.assertIsNone(self.service.motion_controls)

    def test_invalid_report_config_cannot_supply_credentials_alias_or_public_endpoint(self):
        for changed in ({"enabled": 1}, {"request_initial_status": 1}, {"host": "8.8.8.8"},
                        {"host": "127.0.0.1"}, {"host": "printer.example"}, {"executable": "relative"},
                        {"executable_sha256": "bad"}, {"serial": "OTHER123456"}, {"credential_source": "pipe"},
                        {"password": "not-a-credential"}):
            with self.subTest(changed=next(iter(changed))):
                worker = self.enabled(); worker["reports"].update(changed)
                with self.assertRaises(MotionStartupError): report_options(worker)
        for changed in ({"adapter": "studio"}, {"expectedPrinterSerial": "invalid"}):
            with self.assertRaises(MotionStartupError): report_options({**self.enabled(), **changed})
        with self.assertRaises(MotionStartupError): report_options({**self.worker, "reports": {"enabled": False, "host": "192.168.1.9"}})
        with self.assertRaises(MotionStartupError): report_options({**self.worker, "motion": {"enabled": False, "qualification_path": "/unused"}})
        for key in ("reports", "motion"):
            with self.assertRaises(MotionStartupError): report_options({**self.worker, key: None})

    def program(self, tail="time.sleep(60)\n"):
        pid = self.root / "reader.pid"
        script = '''#!/usr/bin/python3
import hashlib,json,os,struct,sys,time,uuid
args=dict(zip(sys.argv[1::2],sys.argv[2::2]))
assert set(args)=={'--config-fd','--report-fd'}
config=json.load(os.fdopen(int(args['--config-fd'])))
assert config['credential_source']=='keychain'
assert config['request_initial_status'] is False
fd=int(args['--report-fd']);session=str(uuid.uuid4())
def send(kind,seq,payload=b''):
 m=dict(schema_version=1,kind=kind,session_id=session,serial_sha256=hashlib.sha256(config['serial'].encode()).hexdigest(),sequence=seq,received_at=time.time(),received_monotonic=time.clock_gettime(time.CLOCK_UPTIME_RAW))
 encoded=json.dumps(m).encode();body=struct.pack('>I',len(encoded))+encoded+payload
 os.write(fd,struct.pack('>I',len(body))+body)
send('subscribed',0)
send('report',1,b'{"print":{"command":"push_status","home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}}}')
'''
        script += "open(" + repr(str(pid)) + ",'w').write(str(os.getpid()))\n" + tail
        self.reader.write_text(script); self.reader.chmod(0o700)
        worker = self.enabled()
        worker["reports"]["executable_sha256"] = hashlib.sha256(self.reader.read_bytes()).hexdigest()
        return worker, pid

    def wait_for_status(self, manager):
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            status = manager.runtime.status()
            if status is not None: return status
            time.sleep(.01)
        self.fail("Synthetic original report did not arrive")

    def test_real_reader_private_pipe_report_reaches_disabled_runtime_and_child_is_reaped(self):
        worker, pid = self.program()
        manager = self.manager(worker)
        manager.start()
        status = self.wait_for_status(manager)
        self.assertEqual(status["serial_sha256"], hashlib.sha256(b"SYNTHETIC12345").hexdigest())
        self.assertTrue(status["idle"]); self.assertEqual(status["home_flags"], 7)
        self.assertFalse(any(status["actions"].values()))
        self.assertEqual(manager.runtime.status()["observed_at"], status["observed_at"])
        self.assertIsNone(manager.runtime.get_adapter())
        self.assertTrue(manager.shutdown())
        self.assertFalse(manager.is_alive()); self.assertIsNone(manager.runtime.status())
        with self.assertRaises(ProcessLookupError): os.kill(int(pid.read_text()), 0)
        self.assertEqual(len(self.diagnostics), 1)

    def test_hash_or_public_permission_change_launches_no_child(self):
        for public in (False, True):
            self.stop = threading.Event(); self.service.motion_controls = None
            worker, _ = self.program()
            if public: self.reader.chmod(0o777)
            else: self.reader.write_text("changed after configuration")
            manager = self.manager(worker)
            with patch("controller.server.report_stream.subprocess.Popen") as launch:
                manager.start(); manager.thread.join(2)
                launch.assert_not_called()
            self.assertFalse(manager.is_alive()); self.assertIsNone(manager.runtime.status())
            self.assertEqual(self.diagnostics[-1]["code"], "report_helper_unqualified")

    def test_malformed_output_retires_without_retry(self):
        worker, _ = self.program("os.write(fd,b'bad framing')\n")
        manager = self.manager(worker)
        manager.start(); manager.thread.join(2)
        self.assertFalse(manager.is_alive()); self.assertIsNone(manager.runtime.status())
        with self.assertRaisesRegex(MotionStartupError, "already_started"): manager.start()
        self.assertEqual(len(self.diagnostics), 1)
        self.assertEqual(self.diagnostics[0]["code"], "report_stream_frame_limit")
        self.assertIsNone(self.diagnostics[0]["retry_after_seconds"])

    def test_real_child_eof_reconnects_with_new_stream_and_stop_ends_recovery(self):
        worker, pid = self.program("")
        def diagnostic(value):
            self.diagnostics.append(value)
            if value["attempt"] == 4: self.stop.set()
        manager = ReportOnlyMotionStartup(self.service, worker, self.stop, diagnostic=diagnostic)
        self.addCleanup(manager.shutdown)
        with patch.object(motion_startup, "REPORT_RETRY_BACKOFF", (.01, .01, .01, .01)):
            manager.start(); manager.thread.join(3)
        self.assertFalse(manager.is_alive()); self.assertIsNone(manager.runtime.status())
        ended = [v for v in self.diagnostics if v["code"] == "report_stream_ended"]
        self.assertEqual(len(ended), 4)
        self.assertEqual(len(manager.runtime._seen_sessions), 4)
        with self.assertRaises(ProcessLookupError): os.kill(int(pid.read_text()), 0)

    def test_precancel_and_thread_start_failure_are_closed_without_subscriber_run(self):
        subscriber = Mock()
        self.stop.set()
        manager = self.manager(subscriber_factory=lambda *a, **k: subscriber)
        with self.assertRaisesRegex(MotionStartupError, "cancelled"): manager.start()
        subscriber.run_once.assert_not_called()
        self.stop = threading.Event(); self.service.motion_controls = None
        thread = Mock(); thread.start.side_effect = RuntimeError("untrusted detail")
        manager = self.manager(subscriber_factory=lambda *a, **k: subscriber, thread_factory=lambda **k: thread)
        with self.assertRaisesRegex(MotionStartupError, "start_failed"): manager.start()
        self.assertTrue(manager.shutdown()); thread.join.assert_not_called()
        subscriber.run_once.assert_not_called()

    def test_unexpected_source_exception_logs_only_fixed_diagnostic(self):
        subscriber = Mock(); subscriber.run_once.side_effect = ValueError("do-not-log-this-private-detail")
        manager = self.manager(subscriber_factory=lambda *a, **k: subscriber)
        manager.start(); manager.thread.join(2)
        subscriber.run_once.assert_called_once_with(manager.runtime.sink_factory, cancel=self.stop)
        self.assertEqual(self.diagnostics, [{"event": "controller_report_source", "code": "report_source_unavailable",
            "attempt": 1, "retry_after_seconds": None}])
        self.assertIsNone(manager.runtime.status())

    def test_permanent_reasons_are_preserved_but_arbitrary_reason_text_is_not(self):
        for code in ("report_credential_unavailable", "report_invalid_credential", "report_authentication_rejected",
                     "report_subscription_rejected", "report_tls_rejected", "report_trust_unavailable",
                     "report_invalid_configuration", "report_protocol_rejected", "report_stream_consumer_failed",
                     "report_stream_stale", "report_stream_order_changed", "report_motion_report_invalid",
                     "report_motion_report_replayed", "report_motion_report_binding_changed",
                     "report_motion_report_disconnected", "report_motion_report_stale", "report_motion_report_reordered",
                     "private-error-must-not-leak"):
            with self.subTest(code=code):
                self.stop = threading.Event(); self.service.motion_controls = None
                subscriber = Mock(); subscriber.run_once.side_effect = ReportStreamError(code)
                manager = self.manager(subscriber_factory=lambda *a, **k: subscriber)
                manager.start(); manager.thread.join(1)
                subscriber.run_once.assert_called_once()
                self.assertFalse(manager.is_alive())
                expected = "report_source_unavailable" if code.startswith("private-") else code
                self.assertEqual(self.diagnostics[-1]["code"], expected)
                self.assertIsNone(self.diagnostics[-1]["retry_after_seconds"])

    def test_handshake_timeouts_retry_but_rejection_remains_terminal(self):
        for code in ("report_authentication_timeout", "report_subscription_timeout", "report_motion_runtime_session_retired"):
            with self.subTest(code=code):
                self.stop = threading.Event(); self.service.motion_controls = None
                subscriber = Mock(); subscriber.run_once.side_effect = [code, "report_authentication_rejected"]
                manager = self.manager(subscriber_factory=lambda *a, **k: subscriber)
                with patch.object(motion_startup, "REPORT_RETRY_BACKOFF", (.01,)):
                    manager.start(); manager.thread.join(1)
                self.assertFalse(manager.is_alive())
                self.assertEqual(subscriber.run_once.call_count, 2)
                self.assertEqual(self.diagnostics[-2]["code"], code)
                self.assertEqual(self.diagnostics[-2]["retry_after_seconds"], .01)
                self.assertEqual(self.diagnostics[-1]["code"], "report_authentication_rejected")
                self.assertIsNone(self.diagnostics[-1]["retry_after_seconds"])
                self.assertIsNone(manager.runtime.status())

    def test_stop_during_backoff_is_responsive_and_never_starts_second_child(self):
        subscriber = Mock(); subscriber.run_once.side_effect = ReportStreamError("report_network_unavailable")
        waiting = threading.Event()
        def diagnostic(value):
            self.diagnostics.append(value); waiting.set()
        manager = ReportOnlyMotionStartup(self.service, self.enabled(), self.stop,
            subscriber_factory=lambda *a, **k: subscriber, diagnostic=diagnostic)
        self.addCleanup(manager.shutdown)
        with patch.object(motion_startup, "REPORT_RETRY_BACKOFF", (30,)):
            manager.start(); self.assertTrue(waiting.wait(1))
            start = time.monotonic(); self.assertTrue(manager.shutdown(timeout=1))
        self.assertLess(time.monotonic() - start, 1)
        subscriber.run_once.assert_called_once()
        self.assertEqual(self.diagnostics[0]["code"], "report_network_unavailable")
        self.assertEqual(self.diagnostics[-1]["code"], "report_cancelled")

    def test_fourth_transient_still_recovers_and_backoff_caps_at_thirty_seconds(self):
        self.assertEqual(motion_startup.REPORT_RETRY_BACKOFF, (1, 3, 10, 30))
        waits = []; received = []
        class Stop(threading.Event):
            def wait(inner, timeout=None):
                waits.append(timeout); return inner.is_set()  # Synthetic time only.
        self.stop = Stop()
        class Subscriber:
            count = 0
            def run_once(inner, factory, *, cancel):
                inner.count += 1
                if inner.count <= 5: return "report_connection_timeout"
                session = str(uuid.uuid4())
                sink = factory(session, hashlib.sha256(b"SYNTHETIC12345").hexdigest())
                sink.receive(b'{"print":{"command":"push_status","home_flag":0,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}}}',
                    TaskStreamReceipt(session, manager.runtime.serial_sha256, 1, time.time(), time.monotonic()))
                received.append(manager.runtime.status()); cancel.set(); return "report_cancelled"
        subscriber = Subscriber()
        manager = self.manager(subscriber_factory=lambda *a, **k: subscriber)
        manager._run()
        self.assertEqual(subscriber.count, 6)
        self.assertEqual(waits, [1, 3, 10, 30, 30])
        self.assertTrue(received[0]["idle"])
        self.assertIsNone(manager.runtime.status())

    def test_disconnect_retires_session_and_old_issued_motion_review_before_recovery(self):
        self.service = ControllerService(self.root / "state", str(uuid.uuid4()))
        self.addCleanup(self.service.close)
        serial = hashlib.sha256(b"SYNTHETIC12345").hexdigest()
        self.service.worker_update("synthetic-primary", {}, {"id": "synthetic-printer", "name": "Synthetic H2C",
            "state": "unknown", "observed_at": utc(time.time()), "cloud_connected": None,
            "identity": {"schema_version": 1, "serial_sha256": serial, "source": "connect_selected_device_ui"}})
        ready = threading.Event(); snapshots = []; sinks = []; adapters = []
        worker = SimpleNamespace(adapter="studio", motion_control=True, request=Mock(), prewarm_motion_capabilities=Mock(return_value=True))
        case = self
        class Subscriber:
            def run_once(inner, factory, *, cancel):
                session = str(uuid.uuid4()); sink = factory(session, serial); sinks.append(sink)
                sink.receive(b'{"print":{"command":"push_status","home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}}}',
                    TaskStreamReceipt(session, serial, 1, time.time(), time.monotonic()))
                snapshots.append(case.service.status()["motion_control"]); adapters.append(manager.runtime.get_adapter())
                if len(snapshots) == 1: return "report_disconnected"
                ready.set(); cancel.wait(2); return "report_cancelled"
        manager = self.manager(self.motion_config(), worker_factory=lambda *a, **k: worker,
            subscriber_factory=lambda *a, **k: Subscriber())
        with patch.object(motion_startup, "REPORT_RETRY_BACKOFF", (.01,)):
            manager.start(); self.assertTrue(ready.wait(2))
            self.assertNotEqual(snapshots[0]["provider_id"], snapshots[1]["provider_id"])
            self.assertNotEqual(snapshots[0]["adapter_session_id"], snapshots[1]["adapter_session_id"])
            with self.assertRaises(MotionError): adapters[0].reports.context("jog", {"axis": "x", "distance_mm": 1})
            with self.assertRaises(MotionError): sinks[0].receive(b'{}', TaskStreamReceipt(
                snapshots[0]["adapter_session_id"], serial, 2, time.time(), time.monotonic()))
            old = {k: snapshots[0][k] for k in ("schema_version", "provider_id", "adapter_session_id",
                "selection_generation", "hardware_generation", "snapshot_id")}
            raw = json.dumps({"id": str(uuid.uuid4()), "controller_id": self.service.controller_id,
                "session_id": self.service.session_id, "kind": "jog", "printer_id": "synthetic-printer",
                "parameters": {"axis": "x", "distance_mm": 1}, "motion_review": old}).encode()
            with self.assertRaisesRegex(ControllerError, "motion_review_changed"): self.service.submit(raw)
            self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)
            worker.request.assert_not_called(); self.assertTrue(manager.shutdown())

    def test_join_timeout_prevents_false_cleanup_success(self):
        fake_thread = Mock(); fake_thread.is_alive.return_value = True
        manager = self.manager(subscriber_factory=Mock(), thread_factory=lambda **k: fake_thread)
        manager.start()
        self.assertFalse(manager.shutdown(timeout=.01))
        fake_thread.join.assert_called_with(timeout=.01)

    def test_main_bind_failure_retires_and_joins_reports_before_closing_service(self):
        self.main_cleanup_case(OSError(errno.EADDRINUSE, "untrusted bind detail"))

    def test_main_keyboard_interrupt_retires_and_joins_reports_before_closing_service(self):
        self.main_cleanup_case(KeyboardInterrupt())

    def main_cleanup_case(self, failure):
        events, managers = [], []
        entered = threading.Event()
        class Subscriber:
            def run_once(inner, factory, *, cancel):
                events.append("report-started"); entered.set()
                cancel.wait(2)
                events.append("report-stopped")
        class Service(ControllerService):
            def close(inner):
                self.assertFalse(managers[0].is_alive())
                events.append("service-closed")
                super().close()
        def report_factory(service, worker, stop, **kwargs):
            manager = ReportOnlyMotionStartup(service, worker, stop,
                subscriber_factory=lambda *a, **k: Subscriber(), **kwargs)
            managers.append(manager); return manager
        def fail_server(*args, **kwargs):
            self.assertTrue(entered.wait(2))
            raise failure
        fake_supervisor = SimpleNamespace(review_observation_qualified=False, supervised_dispatch_authorize=False,
            paired_print_confirmation=False, acknowledge_print=lambda: None)
        argv = ["controller", "--config", str(self.root / "config"), "--worker-config", str(self.root / "worker"),
            "--state", str(self.root / "state"), "--cert", str(self.root / "cert"), "--key", str(self.root / "key")]
        with patch.object(supervised_server, "load_config", return_value={"controller_id": str(uuid.uuid4()), "bearer_token": "synthetic"}), \
             patch.object(supervised_server, "load_worker_config", return_value=self.enabled()), \
             patch.object(supervised_server, "ControllerService", Service), \
             patch.object(supervised_server, "WorkerProcess") as worker_process, \
             patch.object(supervised_server, "WorkerSupervisor", return_value=fake_supervisor), \
             patch.object(supervised_server, "ReportOnlyMotionStartup", side_effect=report_factory), \
             patch.object(supervised_server, "ControllerHTTPServer", side_effect=fail_server), \
             patch("sys.argv", argv), patch("sys.stderr", new_callable=io.StringIO) as stderr:
            self.assertEqual(supervised_server.main(), 0 if isinstance(failure, KeyboardInterrupt) else 1)
            self.assertNotIn("untrusted bind detail", stderr.getvalue())
            self.assertNotIn("SYNTHETIC12345", stderr.getvalue())
            self.assertEqual(worker_process.call_count, 1)  # Only the unchanged primary.
            self.assertNotIn("motion_control", worker_process.call_args.kwargs)
        self.assertEqual(events, ["report-started", "report-stopped", "service-closed"])
        self.assertIsNone(managers[0].runtime.status())


if __name__ == "__main__": unittest.main()
