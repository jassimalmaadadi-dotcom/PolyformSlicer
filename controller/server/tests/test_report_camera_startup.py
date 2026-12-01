"""Offline legacy-host camera fanout: one fake subscriber, no child or socket."""
import hashlib
import io
import json
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import uuid

from controller.server import supervised_server
from controller.server.model_restrictions import ModelRestrictions
from controller.server.motion_control import MotionError
from controller.server.motion_startup import ReportOnlyMotionStartup
from controller.server.native_camera import NativeCameraRegistry
from controller.server.report_stream import ReportStreamError
from controller.server.task_observation import TaskStreamReceipt


class ManualStop:
    def __init__(self): self.stopped = False; self.waits = []
    def is_set(self): return self.stopped
    def set(self): self.stopped = True
    def wait(self, seconds): self.waits.append(seconds); return self.stopped


class FakeThread:
    def __init__(self, **kwargs): self.target = kwargs["target"]; self.started = False
    def start(self): self.started = True
    def is_alive(self): return False
    def join(self, timeout): pass


class IdleProvider:
    def __init__(self, **kwargs):
        self.arguments = kwargs; self.cleanup_pending = False; self.closes = 0
    def close(self): self.closes += 1


class RecordingRegistry(NativeCameraRegistry):
    def __init__(self, *args, **kwargs):
        self.events = []
        super().__init__(*args, **kwargs)
    def begin(self, session, serial_sha):
        self.events.append(("begin", session)); return super().begin(session, serial_sha)
    def receive(self, session, report, receipt):
        self.events.append(("receive", session, receipt)); return super().receive(session, report, receipt)
    def disconnect(self, session):
        self.events.append(("disconnect", session)); return super().disconnect(session)
    def close(self):
        self.events.append(("close",)); return super().close()


class ReportCameraStartupTests(unittest.TestCase):
    def setUp(self):
        self.mono, self.wall = 100.0, 1000.0
        self.serial = "SYNTHETIC12345"
        self.sha = hashlib.sha256(self.serial.encode()).hexdigest()
        self.url = "rtsps://192.168.1.9:322/streaming/live/1"
        self.worker = {"executable": "/synthetic/worker", "application": "/synthetic/Connect.app",
            "executable_sha256": "a" * 64, "printer_id": "legacy-configured-printer", "printer_label": "Synthetic printer",
            "adapter": "connect", "expectedPrinterSerial": self.serial,
            "reports": {"enabled": True, "executable": "/synthetic/report-reader", "executable_sha256": "a" * 64,
                "host": "192.168.1.9", "request_initial_status": True, "status_refresh_seconds": 10},
            "lan_print": {"enabled": True, "executable": "/synthetic/Owner.app/Contents/MacOS/studio-printer-link",
                "executable_sha256": "b" * 64, "root": "/synthetic/Owner.app"}}
        self.temp = __import__("tempfile").TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        restrictions = ModelRestrictions(__import__("pathlib").Path(self.temp.name))
        self.addCleanup(restrictions.close)
        self.service = SimpleNamespace(model_restrictions=restrictions, lock=threading.RLock(), camera=None, motion_controls=None,
            wall=lambda: self.wall, clock=lambda: self.mono)
        self.created, self.diagnostics, self.managers = [], [], []
        self.stop = ManualStop()
        self.registry = RecordingRegistry(self.service, self.worker, monotonic=self.service.clock,
            provider_factory=self.provider)
        self.addCleanup(self.cleanup)

    def cleanup(self):
        for manager in self.managers: manager.shutdown()
        self.registry.close()

    def provider(self, **kwargs):
        value = IdleProvider(**kwargs); self.created.append(value); return value

    def manager(self, *, worker=None, subscriber=None, camera=True, **kwargs):
        subscriber = subscriber or Mock()
        self.subscriber_factory = Mock(return_value=subscriber)
        manager = ReportOnlyMotionStartup(self.service, worker or self.worker, self.stop,
            subscriber_factory=self.subscriber_factory, thread_factory=FakeThread,
            camera_registry=self.registry if camera else None, diagnostic=self.diagnostics.append, **kwargs)
        self.managers.append(manager)
        return manager

    def receipt(self, session, sequence, *, serial_sha=None):
        return TaskStreamReceipt(session, serial_sha or self.sha, sequence, self.wall, self.mono)

    def advance(self, seconds=1): self.mono += seconds; self.wall += seconds

    def raw(self, report): return json.dumps({"print": report}, separators=(",", ":")).encode()

    def full_report(self):
        return {"command": "push_status", "gcode_state": "IDLE", "home_flag": 7,
                "upgrade_state": {"dis_state": 0}, "ipcam": {"rtsp_url": self.url}}

    def test_partial_ipcam_reaches_camera_after_valid_motion_receive_without_granting_motion(self):
        manager = self.manager()
        session = str(uuid.uuid4()); sink = manager._camera_sink_factory(session, self.sha)
        receipt = self.receipt(session, 1)
        # No motion fields and no push_status command: valid authenticated JSON
        # still carries a usable camera endpoint, with its original receipt.
        self.assertFalse(sink.receive(self.raw({"ipcam": {"rtsp_url": self.url}}), receipt))
        self.assertEqual(len(self.created), 1)
        self.assertIs(self.service.camera, self.created[0])
        source = self.registry.observe()
        self.assertEqual(source.camera_url, self.url)
        self.assertEqual(source.observed_monotonic, receipt.received_uptime)
        self.assertEqual(source.binding.source_session_id, session)
        self.assertEqual(source.binding.printer_id, self.worker["printer_id"])
        self.assertIs(self.registry.events[-1][2], receipt)
        self.assertFalse(manager.runtime.enabled); self.assertIsNone(manager.runtime.worker)
        self.assertIsNone(manager.runtime.get_adapter()); self.assertIsNone(manager.runtime.status())
        self.subscriber_factory.assert_called_once()
        self.assertNotIn("owner_helper", self.subscriber_factory.call_args.kwargs)
        self.assertEqual(self.subscriber_factory.call_args.args, ("/synthetic/report-reader", "a" * 64))

    def test_partial_status_refresh_preserves_cached_endpoint_and_original_age(self):
        manager = self.manager(); session = str(uuid.uuid4())
        sink = manager._camera_sink_factory(session, self.sha)
        sink.receive(self.raw({"ipcam": {"rtsp_url": self.url}}), self.receipt(session, 1))
        original = self.registry.observe()
        self.advance(3)
        self.assertIs(self.registry.observe(), original)
        sink.receive(self.raw({"command": "push_status", "gcode_state": "IDLE"}), self.receipt(session, 2))
        self.assertEqual(len(self.created), 1)
        self.assertEqual(self.registry.observe().camera_url, self.url)
        self.assertEqual(self.registry.observe().observed_monotonic, 103)
        self.assertIsNone(manager.runtime.get_adapter())

    def test_motion_validation_failure_cannot_install_or_keep_camera(self):
        manager = self.manager(); session = str(uuid.uuid4())
        sink = manager._camera_sink_factory(session, self.sha)
        malformed = {**self.full_report(), "home_flag": "invalid"}
        with self.assertRaises(MotionError): sink.receive(self.raw(malformed), self.receipt(session, 1))
        self.assertEqual(self.created, []); self.assertIsNone(self.service.camera)
        self.assertIsNone(self.registry.observe())
        self.assertFalse(any(event[0] == "receive" for event in self.registry.events))
        self.assertIsNone(manager.runtime.status())

    def test_later_motion_feed_failure_retires_already_attached_camera(self):
        manager = self.manager(); session = str(uuid.uuid4())
        sink = manager._camera_sink_factory(session, self.sha)
        sink.receive(self.raw(self.full_report()), self.receipt(session, 1))
        first = self.service.camera
        self.advance()
        with self.assertRaises(MotionError):
            sink.receive(self.raw({**self.full_report(), "gcode_state": 7}), self.receipt(session, 2))
        self.assertIsNone(self.service.camera); self.assertIsNone(self.registry.observe())
        self.assertEqual(first.closes, 1)
        self.assertEqual(len([event for event in self.registry.events if event[0] == "receive"]), 1)

    def test_explicit_disabled_endpoint_detaches_without_enabling_motion(self):
        manager = self.manager(); session = str(uuid.uuid4())
        sink = manager._camera_sink_factory(session, self.sha)
        sink.receive(self.raw(self.full_report()), self.receipt(session, 1))
        self.assertFalse(any(manager.runtime.status()["actions"].values()))
        self.advance()
        sink.receive(self.raw({"ipcam": {"rtsp_url": "disable"}}), self.receipt(session, 2))
        self.assertIsNone(self.service.camera); self.assertEqual(len(self.created), 1)
        self.assertIsNone(manager.runtime.get_adapter())

    def test_new_epoch_and_old_disconnect_cannot_rebind_camera(self):
        manager = self.manager(); first_session, second_session = str(uuid.uuid4()), str(uuid.uuid4())
        old = manager._camera_sink_factory(first_session, self.sha)
        old.receive(self.raw(self.full_report()), self.receipt(first_session, 1))
        first = self.service.camera
        current = manager._camera_sink_factory(second_session, self.sha)
        current.receive(self.raw(self.full_report()), self.receipt(second_session, 1))
        second = self.service.camera
        self.assertIsNot(first, second); self.assertEqual(first.closes, 1)
        old.disconnect()
        with self.assertRaises(MotionError): old.receive(self.raw(self.full_report()), self.receipt(first_session, 2))
        self.assertIs(self.service.camera, second)
        self.assertEqual(self.registry.observe().binding.source_session_id, second_session)
        current.disconnect()
        self.assertIsNone(self.service.camera); self.assertEqual(second.closes, 1)

    def test_invalid_new_motion_factory_retires_prior_camera_before_refusing(self):
        manager = self.manager(); session = str(uuid.uuid4())
        sink = manager._camera_sink_factory(session, self.sha)
        sink.receive(self.raw(self.full_report()), self.receipt(session, 1))
        with self.assertRaises(MotionError): manager._camera_sink_factory(str(uuid.uuid4()), "0" * 64)
        self.assertIsNone(self.service.camera); self.assertIsNone(self.registry.observe())
        self.assertEqual(self.created[0].closes, 1)

    def test_recovery_reuses_one_subscriber_with_fresh_camera_epochs(self):
        sessions = [str(uuid.uuid4()), str(uuid.uuid4())]
        parent = self
        class Subscriber:
            def __init__(self): self.calls = 0
            def run_once(self, factory, *, cancel):
                session = sessions[self.calls]; self.calls += 1
                sink = factory(session, parent.sha)
                sink.receive(parent.raw(parent.full_report()), parent.receipt(session, 1))
                return "report_disconnected" if self.calls == 1 else "report_authentication_rejected"
        subscriber = Subscriber(); manager = self.manager(subscriber=subscriber)
        manager._run()
        self.subscriber_factory.assert_called_once(); self.assertEqual(subscriber.calls, 2)
        self.assertEqual(self.stop.waits, [1])
        self.assertEqual([event[1] for event in self.registry.events if event[0] == "begin"], sessions)
        self.assertEqual(len(self.created), 2)
        self.assertTrue(all(provider.closes == 1 for provider in self.created))
        self.assertTrue(self.registry.closed); self.assertIsNone(self.service.camera)
        self.assertFalse(manager.runtime.enabled)

    def test_unexpected_subscriber_failure_disconnects_source_and_sanitizes_diagnostic(self):
        parent = self
        class Subscriber:
            def run_once(self, factory, *, cancel):
                session = str(uuid.uuid4()); sink = factory(session, parent.sha)
                sink.receive(parent.raw(parent.full_report()), parent.receipt(session, 1))
                raise ValueError("private report detail must not be logged")
        manager = self.manager(subscriber=Subscriber()); manager._run()
        self.assertIsNone(self.service.camera); self.assertTrue(self.registry.closed)
        self.assertEqual(self.created[0].closes, 1)
        self.assertEqual(self.diagnostics[0]["code"], "report_source_unavailable")
        self.assertNotIn("private report", str(self.diagnostics))

    def test_report_disabled_is_inert_even_if_registry_was_supplied(self):
        worker = {**self.worker, "reports": {"enabled": False}}
        registry, subscriber, runtime, thread = Mock(), Mock(), Mock(), Mock()
        manager = ReportOnlyMotionStartup(self.service, worker, self.stop, camera_registry=registry,
            subscriber_factory=subscriber, runtime_factory=runtime, thread_factory=thread)
        manager.start(); manager.shutdown()
        subscriber.assert_not_called(); runtime.assert_not_called(); thread.assert_not_called()
        registry.assert_not_called(); self.assertEqual(registry.method_calls, [])
        self.assertIsNone(self.service.camera); self.assertIsNone(self.service.motion_controls)

    def test_shutdown_and_precancel_close_registry_without_running_subscriber(self):
        manager = self.manager(); subscriber = self.subscriber_factory.return_value
        self.stop.set()
        with self.assertRaises(ValueError): manager.start()
        subscriber.run_once.assert_not_called()
        self.assertTrue(self.registry.closed); self.assertIsNone(self.service.camera)

    def test_composition_is_idle_and_requires_both_existing_report_and_owner_helper(self):
        factory = Mock(return_value="idle-registry")
        self.assertEqual(supervised_server.prepare_camera_registry(self.service, self.worker, registry_factory=factory), "idle-registry")
        factory.assert_called_once_with(self.service, self.worker, monotonic=self.service.clock)
        for updates in ({"reports": {"enabled": False}}, {"lan_print": {**self.worker["lan_print"], "enabled": False}},
                        {"lan_print": None}):
            factory.reset_mock()
            self.assertIsNone(supervised_server.prepare_camera_registry(self.service, {**self.worker, **updates}, registry_factory=factory))
            factory.assert_not_called()
        bad_pin = {**self.worker, "lan_print": {**self.worker["lan_print"], "executable_sha256": "invalid"}}
        with self.assertRaises(ValueError):
            supervised_server.prepare_camera_registry(self.service, bad_pin, registry_factory=factory)
        factory.assert_not_called()

    def test_supervised_main_passes_idle_registry_into_the_single_existing_report_manager(self):
        registry = Mock(); reports = Mock(); reports.shutdown.return_value = True
        service = Mock(); thread = Mock(); thread.is_alive.return_value = False
        supervisor = SimpleNamespace(review_observation_qualified=False, supervised_dispatch_authorize=False,
            paired_print_confirmation=False, acknowledge_print=lambda: None)
        server = Mock(); server.serve_forever.side_effect = KeyboardInterrupt()
        argv = ["controller", "--config", "/synthetic/config", "--worker-config", "/synthetic/worker",
                "--state", "/synthetic/state", "--cert", "/synthetic/cert", "--key", "/synthetic/key"]
        with patch.object(supervised_server, "load_config", return_value={"controller_id": str(uuid.uuid4()), "bearer_token": "synthetic"}), \
             patch.object(supervised_server, "load_worker_config", return_value=self.worker), \
             patch.object(supervised_server, "ControllerService", return_value=service), \
             patch.object(supervised_server, "WorkerProcess") as worker_factory, \
             patch.object(supervised_server, "WorkerSupervisor", return_value=supervisor), \
             patch.object(supervised_server, "start_lan_print", return_value=(None, None)), \
             patch.object(supervised_server, "prepare_camera_registry", return_value=registry) as registry_factory, \
             patch.object(supervised_server, "ReportOnlyMotionStartup", return_value=reports) as report_factory, \
             patch.object(supervised_server, "ControllerHTTPServer", return_value=server), \
             patch.object(supervised_server.threading, "Thread", return_value=thread), \
             patch("sys.argv", argv), patch("sys.stdout", new_callable=io.StringIO):
            self.assertEqual(supervised_server.main(), 0)
        registry_factory.assert_called_once_with(service, self.worker)
        report_factory.assert_called_once()
        self.assertIs(report_factory.call_args.kwargs["camera_registry"], registry)
        reports.start.assert_called_once(); reports.shutdown.assert_called_once()
        registry.close.assert_called_once(); worker_factory.assert_called_once()
        service.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
