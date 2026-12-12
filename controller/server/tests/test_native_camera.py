"""Synthetic authenticated-report source selection. No helper or socket."""
import hashlib
import json
from types import SimpleNamespace
import threading
import time
import unittest
import uuid

from controller.server.native_camera import NativeCameraRegistry, valid_camera_url
from controller.server.native_server import NativeReportSink
from controller.server.task_observation import TaskStreamReceipt


class FakeProvider:
    def __init__(self, **kwargs):
        self.arguments = kwargs
        self.cleanup_pending = False
        self.closes = 0

    def close(self):
        self.closes += 1


class NativeCameraTests(unittest.TestCase):
    def setUp(self):
        self.clock = 100.0
        self.serial = 'SYNTHETIC12345'
        self.sha = hashlib.sha256(self.serial.encode()).hexdigest()
        self.session = str(uuid.uuid4())
        self.url = 'rtsps://192.168.1.9:322/streaming/live/1'
        self.service = SimpleNamespace(lock=threading.RLock(), camera=None, worker=None)
        self.created = []

        def factory(**kwargs):
            provider = FakeProvider(**kwargs)
            self.created.append(provider)
            return provider

        worker = {'reports': {'host': '192.168.1.9'}, 'expectedPrinterSerial': self.serial,
                  'lan_print': {'executable': '/synthetic/never-launched', 'executable_sha256': 'a' * 64}}
        self.registry = NativeCameraRegistry(self.service, worker, provider_factory=factory,
                                             monotonic=lambda: self.clock)
        self.registry.begin(self.session, self.sha)

    def tearDown(self):
        self.registry.close()

    def receipt(self, sequence, stamp=None, session=None):
        return TaskStreamReceipt(session or self.session, self.sha, sequence, time.time(),
                                 self.clock if stamp is None else stamp)

    def report(self, sequence, report, **kwargs):
        self.registry.receive(self.session, report, self.receipt(sequence, **kwargs))

    def testIdleAndAuthenticatedPartialReportBeforeGcodeState(self):
        self.assertIsNone(self.service.camera)
        self.assertEqual(self.created, [])
        sink = NativeReportSink(self.service, self.serial, self.session, self.sha, self.registry)
        sink.receive(json.dumps({'print': {'ipcam': {'rtsp_url': self.url}}}), self.receipt(1))
        self.assertEqual(len(self.created), 1)
        self.assertIs(self.service.camera, self.created[0])
        self.assertIsNone(self.service.worker)
        source = self.created[0].arguments['observe_source']()
        self.assertEqual(source.camera_url, self.url)
        self.assertEqual(source.binding.source_session_id, self.session)
        self.assertEqual(source.observed_monotonic, 100)

    def testRereadingCannotRenewSourceAndNewReportKeepsOriginalReceiptAge(self):
        self.report(1, {'ipcam': {'rtsp_url': self.url}})
        source = self.registry.observe()
        self.clock += 10
        self.assertIs(self.registry.observe(), source)
        self.assertEqual(source.observed_monotonic, 100)
        self.report(2, {'gcode_state': 'IDLE'}, stamp=108)
        self.assertEqual(len(self.created), 1)
        self.assertEqual(self.registry.observe().observed_monotonic, 108)
        self.assertEqual(self.registry.observe().camera_url, self.url)

    def testManagedPrinterIdentityMatchesExistingStatusWithoutReplacingIt(self):
        self.registry.close()
        worker = {'printer_id': 'managed-printer', 'reports': {'host': '192.168.1.9'},
                  'expectedPrinterSerial': self.serial,
                  'lan_print': {'executable': '/synthetic/never-launched', 'executable_sha256': 'a' * 64}}
        self.registry = NativeCameraRegistry(self.service, worker, provider_factory=FakeProvider,
                                             monotonic=lambda: self.clock)
        self.registry.begin(self.session, self.sha)
        self.report(1, {'ipcam': {'rtsp_url': self.url}})
        self.assertEqual(self.registry.observe().binding.printer_id, 'managed-printer')

    def testDisabledOrInvalidExplicitEndpointRetiresSource(self):
        self.report(1, {'ipcam': {'rtsp_url': self.url}})
        first = self.service.camera
        self.report(2, {'ipcam': {'rtsp_url': 'disable'}})
        self.assertIsNone(self.service.camera)
        self.assertIsNone(self.registry.observe())
        self.assertEqual(first.closes, 1)
        self.report(3, {'gcode_state': 'IDLE'})
        self.assertEqual(len(self.created), 1)
        self.report(4, {'ipcam': {'rtsp_url': 'rtsps://other.invalid/streaming/live/'}})
        self.assertEqual(len(self.created), 1)

    def testOldDisconnectCannotRetireNewAuthenticatedSession(self):
        self.report(1, {'ipcam': {'rtsp_url': self.url}})
        old = self.session
        self.session = str(uuid.uuid4())
        self.registry.begin(self.session, self.sha)
        self.report(1, {'ipcam': {'rtsp_url': self.url}})
        current = self.service.camera
        self.registry.disconnect(old)
        self.assertIs(self.service.camera, current)
        self.assertEqual(current.closes, 0)
        self.assertEqual(self.registry.observe().binding.source_session_id, self.session)

    def testRetiringChildBlocksReplacementUntilItIsReaped(self):
        self.report(1, {'ipcam': {'rtsp_url': self.url}})
        first = self.service.camera
        first.cleanup_pending = True
        alternate = 'rtsps://192.168.1.9:322/streaming/live/'
        self.report(2, {'ipcam': {'rtsp_url': alternate}})
        self.assertEqual(len(self.created), 1)
        self.assertIsNone(self.service.camera)
        first.cleanup_pending = False
        self.report(3, {'gcode_state': 'IDLE'})
        self.assertEqual(len(self.created), 2)
        self.assertEqual(self.registry.observe().camera_url, alternate)

    def testFutureStaleAndReorderedReportsCannotRefreshCamera(self):
        self.report(1, {'ipcam': {'rtsp_url': self.url}})
        original = self.registry.observe()
        for sequence, stamp in [(1, 100), (2, 84), (2, 101), (2, float('nan'))]:
            with self.assertRaises(ValueError):
                self.report(sequence, {'gcode_state': 'IDLE'}, stamp=stamp)
            self.assertIs(self.registry.observe(), original)

    def testEndpointValidationRetainsReportedPathAndRejectsForeignOrPlaintextTargets(self):
        self.assertTrue(valid_camera_url(self.url, '192.168.1.9'))
        self.assertTrue(valid_camera_url('rtsps://192.168.1.9/streaming/live/', '192.168.1.9'))
        for url in ['rtsp://192.168.1.9/live', 'rtsps://192.168.1.9:443/live',
                    'rtsps://user:secret@192.168.1.9/live', 'rtsps://192.168.1.9/live#fragment',
                    'rtsps://192.168.1.9/%0d%0alive', 'rtsps://192.168.1.9.evil/live']:
            self.assertFalse(valid_camera_url(url, '192.168.1.9'))


if __name__ == '__main__':
    unittest.main()
