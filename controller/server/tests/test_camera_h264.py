"""Offline encoded IPC/leases: synthetic bitstreams and fake helper only."""
from dataclasses import replace
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import struct
import tempfile
import threading
from types import SimpleNamespace
import unittest
import uuid

from controller.server.camera import CameraBinding, CameraError
from controller.server.camera_h264 import (H264FrameDecoder, H264CameraProvider,
    ExclusiveCameraProvider, MAX_BODY, MAX_GOP_BYTES, MAX_ACCESS_UNITS, format_id)
from controller.server.direct_camera import DirectCameraProvider, DirectCameraSource
from controller.server.native_camera import NativeCameraRegistry
from controller.server.task_observation import TaskStreamReceipt
from controller.server.tests.test_direct_camera import Clock, FakeProcess, FakeThread

SERIAL = 'SYNTHETIC1234'
SHA = hashlib.sha256(SERIAL.encode()).hexdigest()


class Bits:
    def __init__(self): self.data = ''
    def bits(self, value, count=1): self.data += format(value, '0' + str(count) + 'b'); return self
    def ue(self, value):
        code = format(value + 1, 'b'); self.data += '0' * (len(code) - 1) + code; return self
    def bytes(self):
        bits = self.data + '1'; bits += '0' * (-len(bits) % 8)
        return int(bits, 2).to_bytes(len(bits) // 8, 'big')


def parameters(width=1680, height=1080):
    coded_height = (height + 15) // 16 * 16
    s = Bits().bits(66, 8).bits(0, 8).bits(40, 8).ue(0).ue(0).ue(0).ue(0).ue(1).bits(0)
    s.ue(width // 16 - 1).ue(coded_height // 16 - 1).bits(1).bits(1).bits(1)
    s.ue(0).ue(0).ue(0).ue((coded_height - height) // 2).bits(0)
    p = Bits().ue(0).ue(0).bits(0).bits(0).ue(0).ue(0).ue(0).bits(0).bits(0, 2)
    p.ue(0).ue(0).ue(0).bits(4, 3)
    return b'\x67' + s.bytes(), b'\x68' + p.bytes()


SPS, PPS = parameters()
FORMAT = format_id(SPS, PPS)


def avcc(idr=True, size=0):
    nal = bytes([0x65 if idr else 0x41]) + Bits().ue(0).ue(2 if idr else 0).ue(0).bytes() + b'\x55' * size
    return struct.pack('>I', len(nal)) + nal


def wire(binding, *, kind='frame', sequence=2, stamp=1000., rtp=0, idr=True, payload=None, updates=None):
    value = dict(schema_version=2, kind=kind, session_id=binding.source_session_id,
        serial_sha256=binding.serial_sha256, sequence=sequence, received_monotonic=stamp)
    if kind == 'config':
        value.update(format_id=FORMAT, sps=base64.b64encode(SPS).decode(), pps=base64.b64encode(PPS).decode(),
                     width=1680, height=1080, timescale=90000)
    elif kind == 'frame':
        value.update(format_id=FORMAT, rtp_timestamp=rtp, is_idr=idr)
    elif kind == 'error':
        value['code'] = 'cancelled'
    value.update(updates or {})
    metadata = json.dumps(value, separators=(',', ':')).encode()
    payload = avcc(idr) if payload is None and kind == 'frame' else (payload or b'')
    return struct.pack('>II', 4 + len(metadata) + len(payload), len(metadata)) + metadata + payload


def unpack(packet):
    size, length = struct.unpack_from('>II', packet)
    assert size == len(packet) - 4
    return json.loads(packet[8:8 + length]), packet[8 + length:]


class H264DecoderTests(unittest.TestCase):
    def setUp(self):
        self.clock, self.host = Clock(100), Clock(1000)
        self.binding = CameraBinding('synthetic-printer', SHA, str(uuid.uuid4()))
    def decoder(self):
        return H264FrameDecoder(self.binding, monotonic=self.clock, host_uptime=self.host)
    def configured(self):
        decoder = self.decoder(); decoder.feed(wire(self.binding, kind='config', sequence=1)); return decoder

    def test_fragmented_native_format_and_thirty_fps_are_preserved(self):
        decoder = self.decoder(); output = []
        raw = wire(self.binding, kind='config', sequence=1) + wire(self.binding, rtp=0) + wire(self.binding, sequence=3, rtp=3000, idr=False)
        for byte in raw:
            output.extend(decoder.feed(bytes([byte])))
        self.assertEqual([record.kind for record in output], ['config', 'frame', 'frame'])
        self.assertEqual((output[0].metadata['width'], output[0].metadata['height']), (1680, 1080))
        self.assertEqual(output[-1].metadata['rtp_timestamp'], 3000)
        self.assertEqual(output[-1].received_monotonic, 100)
        self.assertEqual(output[-1].payload, avcc(False))

    def test_invalid_identity_age_hash_base64_and_metadata_fail_closed(self):
        for update in ({'session_id': str(uuid.uuid4())}, {'serial_sha256': '0' * 64},
                {'schema_version': True}, {'extra': 1}, {'received_monotonic': 997},
                {'received_monotonic': 1001}, {'received_monotonic': float('nan')},
                {'format_id': '0' * 64}, {'sps': base64.b64encode(SPS).decode() + '\n'},
                {'pps': base64.b64encode(b'bad').decode()}, {'width': 1920}, {'timescale': True}):
            decoder = self.decoder()
            with self.subTest(update=update), self.assertRaises(CameraError):
                decoder.feed(wire(self.binding, kind='config', sequence=1, updates=update))
            self.assertTrue(decoder.closed)

    def test_idr_and_avcc_lengths_counts_types_replay_and_rtp_wrap(self):
        for raw in (avcc(False), b'', b'\0\0\0\0', avcc() + b'x', avcc() * 257,
                    struct.pack('>I', 1048577) + b'\x65'):
            with self.subTest(size=len(raw)), self.assertRaises(CameraError):
                self.configured().feed(wire(self.binding, payload=raw))
        for update in ({'is_idr': False}, {'rtp_timestamp': True}, {'rtp_timestamp': 2**32}):
            with self.assertRaises(CameraError):
                self.configured().feed(wire(self.binding, updates=update))
        decoder = self.configured(); decoder.feed(wire(self.binding, rtp=0xfffffff0))
        decoder.feed(wire(self.binding, sequence=3, rtp=3000, idr=False))
        for rtp in (3000, 0):
            bad = self.configured(); bad.feed(wire(self.binding, rtp=3000))
            with self.assertRaises(CameraError): bad.feed(wire(self.binding, sequence=3, rtp=rtp))

    def test_unconfigured_oversize_truncated_and_post_terminal_records_fail(self):
        with self.assertRaises(CameraError): self.decoder().feed(wire(self.binding))
        with self.assertRaises(CameraError): self.decoder().feed(struct.pack('>I', MAX_BODY + 1))
        decoder = self.decoder(); decoder.feed(wire(self.binding, kind='config', sequence=1)[:-1])
        with self.assertRaises(CameraError): decoder.finish()
        for kind in ('closed', 'error'):
            decoder = self.decoder()
            self.assertEqual(decoder.feed(wire(self.binding, kind=kind, sequence=1))[0].kind, kind)
            with self.assertRaises(CameraError): decoder.feed(wire(self.binding))
        with self.assertRaises(CameraError):
            self.decoder().feed(wire(self.binding, kind='error', updates={'code': 'private error'}))


class H264ProviderTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name).resolve() / 'synthetic-helper'; self.path.write_bytes(b'never executed'); self.path.chmod(0o700)
        self.pin = hashlib.sha256(self.path.read_bytes()).hexdigest()
        self.clock, self.host = Clock(100), Clock(1000)
        self.binding = CameraBinding('synthetic-printer', SHA, str(uuid.uuid4()))
        self.source = DirectCameraSource(self.binding, '192.168.1.9', SERIAL,
            'rtsps://192.168.1.9/streaming/live/1', 1, 100)
        self.children, self.arguments = [], []
        self.provider = self.make(H264CameraProvider)
        self.addCleanup(self.provider.close)

    def make(self, cls):
        def spawn(argv, **kwargs):
            configuration = json.loads(os.read(int(argv[2]), 4096))
            self.assertEqual(set(configuration), {'schema_version', 'host', 'serial', 'camera_url', 'source_session_id'})
            self.arguments.append((argv, kwargs))
            child = FakeProcess(int(argv[4])); self.children.append(child); return child
        return cls(binding=self.binding, executable=self.path, executable_sha256=self.pin,
            observe_source=lambda: self.source, process_factory=spawn, monotonic=self.clock,
            host_uptime=self.host, thread_factory=FakeThread)

    def consume(self, data):
        self.provider._consume(self.provider.process, self.provider.epoch, data)

    def start(self):
        session = self.provider.subscribe()['session_id']
        self.consume(wire(self.binding, kind='config', sequence=1) + wire(self.binding))
        return session

    def advance(self, seconds):
        self.clock.value += seconds; self.host.value += seconds
        self.source = replace(self.source, sequence=self.source.sequence + 1, observed_monotonic=self.clock())

    def test_idle_heartbeat_only_renewal_shared_source_and_original_clock(self):
        self.assertEqual(self.children, [])
        self.provider.status(); self.assertEqual(self.children, [])
        first = self.start(); second = self.provider.subscribe()['session_id']
        self.assertEqual(len(self.children), 1)
        self.assertEqual(self.arguments[0][0][1], '--camera-h264-config-fd')
        token = self.provider.open_stream(first)
        config, _ = unpack(self.provider.next_record(first, token, timeout=0))
        frame, _ = unpack(self.provider.next_record(first, token, timeout=0))
        self.assertEqual((config['sequence'], frame['sequence']), (1, 2))
        self.assertEqual(config['received_monotonic'], 100)
        self.assertEqual(frame['source_session_id'], self.binding.source_session_id)
        self.assertEqual(frame['session_id'], first)
        self.advance(1)
        nonce = str(uuid.uuid4()); heartbeat = self.provider.heartbeat(first, nonce)
        self.assertEqual(heartbeat['server_monotonic'], 101)
        with self.assertRaises(CameraError): self.provider.heartbeat(first, nonce)
        self.assertEqual(self.provider.subscribers[second], 100)
        self.provider.status(); self.provider.next_record(first, token, timeout=0)
        self.assertEqual(self.provider.subscribers[first], 101)
        with self.assertRaises(CameraError): self.provider.subscribe()

    def test_disconnect_retires_only_own_lease_and_last_viewer_reaps(self):
        first = self.start(); second = self.provider.subscribe()['session_id']
        token = self.provider.open_stream(first)
        with self.assertRaises(CameraError): self.provider.open_stream(first)
        self.provider.close_stream(first, token)
        self.assertNotIn(first, self.provider.subscribers)
        self.assertIn(second, self.provider.subscribers)
        self.assertIsNotNone(self.provider.process)
        self.provider.release(second)
        self.assertIsNone(self.provider.process)
        self.assertTrue(self.children[0].stdin.closed)
        self.assertFalse(self.provider.cleanup_pending)

    def test_continuation_buffer_bound_lag_resync_and_expiry(self):
        first = self.start(); token = self.provider.open_stream(first)
        self.provider.next_record(first, token, timeout=0); self.provider.next_record(first, token, timeout=0)
        for index in range(1, 100):
            self.advance(.01)
            self.consume(wire(self.binding, sequence=index + 2, stamp=self.host(), rtp=index * 3000,
                              idr=index == 99, payload=avcc(index == 99, 24000)))
        self.assertLessEqual(self.provider.buffer_bytes, MAX_GOP_BYTES)
        self.assertLessEqual(len(self.provider.frames), MAX_ACCESS_UNITS)
        config, _ = unpack(self.provider.next_record(first, token, timeout=0))
        frame, _ = unpack(self.provider.next_record(first, token, timeout=0))
        self.assertEqual(config['kind'], 'config'); self.assertTrue(frame['is_idr'])
        self.assertGreater(config['sequence'], 2)
        self.assertEqual(config['received_monotonic'], 100, 'Config is not restamped')
        self.advance(8.1)
        with self.assertRaises(CameraError): self.provider.heartbeat(first, str(uuid.uuid4()))
        self.assertIsNone(self.provider.process)
        self.assertEqual(len(self.children), 1)

    def test_source_epoch_and_duplicate_frame_stop_without_get_restart(self):
        first = self.start()
        self.consume(wire(self.binding, sequence=3, stamp=self.host(), rtp=0))
        self.assertIsNone(self.provider.process)
        with self.assertRaises(CameraError): self.provider.open_stream(first)
        with self.assertRaises(CameraError): self.provider.heartbeat(first, str(uuid.uuid4()))
        self.assertEqual(len(self.children), 1)
        second = self.provider.subscribe()['session_id']
        self.source = replace(self.source, binding=CameraBinding(self.binding.printer_id, SHA, str(uuid.uuid4())))
        with self.assertRaises(CameraError): self.provider.open_stream(second)
        self.assertIsNone(self.provider.process)

    def test_heartbeat_expires_independent_lease_while_new_frames_keep_arriving(self):
        first = self.start(); second = self.provider.subscribe()['session_id']
        for index in range(1, 10):
            self.advance(1)
            self.consume(wire(self.binding, sequence=index + 2, stamp=self.host(), rtp=index * 90000, idr=False))
            if index % 2 == 0:
                self.provider.heartbeat(first, str(uuid.uuid4()))
            self.provider.status()
        self.assertIn(first, self.provider.subscribers)
        self.assertNotIn(second, self.provider.subscribers)
        with self.assertRaises(CameraError): self.provider.open_stream(second)
        self.assertEqual(len(self.children), 1)

    def test_worker_qualification_pin_is_preserved_by_strict_config_parser(self):
        from controller.server.supervised_server import load_worker_config
        from controller.server.supervisor import SupervisorError
        value = dict(executable=str(self.path), executable_sha256=self.pin, application='/synthetic.app',
            printer_id='synthetic-printer', printer_label='Synthetic', adapter='connect', expectedPrinterSerial=SERIAL,
            reports=dict(enabled=True, executable=str(self.path), executable_sha256=self.pin,
                         host='192.168.1.9', request_initial_status=True),
            lan_print=dict(enabled=True, executable=str(self.path), executable_sha256=self.pin, root=str(self.path.parent)),
            camera_h264_qualified_sha256=self.pin)
        path = self.path.parent / 'worker.json'
        path.write_text(json.dumps(value)); path.chmod(0o600)
        self.assertEqual(load_worker_config(path)['camera_h264_qualified_sha256'], self.pin)
        for pin in (True, '0' * 64, 'bad'):
            path.write_text(json.dumps({**value, 'camera_h264_qualified_sha256': pin}))
            with self.assertRaises(SupervisorError): load_worker_config(path)
        value['lan_print']['camera_h264_enabled'] = True
        path.write_text(json.dumps(value))
        with self.assertRaises(SupervisorError): load_worker_config(path)

    def test_exclusive_modes_and_unreaped_retirement_block_replacement(self):
        jpeg = self.make(DirectCameraProvider); self.addCleanup(jpeg.close)
        facade = ExclusiveCameraProvider(jpeg, self.provider); self.addCleanup(facade.close)
        self.assertTrue(facade.h264_live_available)
        old = facade.subscribe()['session_id']
        with self.assertRaises(CameraError): facade.h264_subscribe()
        facade.release(old)
        current = facade.h264_subscribe()['session_id']
        with self.assertRaises(CameraError): facade.subscribe()
        self.children[-1].stuck = True
        facade.h264_release(current)
        self.assertTrue(facade.cleanup_pending)
        with self.assertRaises(CameraError): facade.subscribe()
        self.children[-1].stuck = False
        self.children[-1].terminate()
        self.assertFalse(facade.cleanup_pending)


class H264RegistryTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock(100)
        self.session = str(uuid.uuid4())
        self.service = SimpleNamespace(lock=threading.RLock(), camera=None, worker=None)
        self.worker = dict(reports={'host': '192.168.1.9'}, expectedPrinterSerial=SERIAL,
            lan_print=dict(executable='/synthetic/never-run', executable_sha256='a' * 64))
    def receipt(self, sequence):
        return TaskStreamReceipt(self.session, SHA, sequence, 100, self.clock())
    def test_qualification_defaults_off_and_is_bound_to_the_exact_helper_pin(self):
        for worker, qualified in ((self.worker, False),
                ({**self.worker, 'camera_h264_qualified_sha256': 'a' * 64}, True)):
            registry = NativeCameraRegistry(self.service, worker, monotonic=self.clock)
            registry.begin(self.session, SHA)
            registry.receive(self.session, {'ipcam': {'rtsp_url': 'rtsps://192.168.1.9/live'}}, self.receipt(1))
            self.assertEqual(bool(getattr(self.service.camera, 'h264_live_available', False)), qualified)
            if qualified:
                self.assertIsNone(self.service.camera.jpeg.process)
                self.assertIsNone(self.service.camera.h264.process)
                self.clock.value += 16
                self.assertFalse(self.service.camera.h264_live_available)
                self.clock.value = 100
            registry.close()
        with self.assertRaises(ValueError):
            NativeCameraRegistry(self.service, {**self.worker, 'camera_h264_qualified_sha256': 'b' * 64})


if __name__ == '__main__': unittest.main()
