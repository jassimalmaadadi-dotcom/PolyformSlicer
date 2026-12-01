"""Bounded encoded H264 camera IPC, leases and mode-exclusive source ownership.

No decoding, credentials or media files. Only explicit subscribe launches the
same pinned credential-owning helper; report observations retain original age.
"""
from __future__ import annotations

import base64
from collections import deque
from dataclasses import dataclass, field
import hashlib
import json
import struct
import threading
import time
from types import SimpleNamespace
import uuid

from .camera import CameraBinding, CameraError
from .camera_video import AVCConfiguration, _sps, _pps, _access_unit
from .direct_camera import (DirectCameraProvider, HELPER_ERROR_CODES, _constant,
    _finite, _object, _require, _uuid)
from .report_stream import _host_uptime

MAX_METADATA = 16 * 1024
MAX_PAYLOAD = 1024 * 1024
MAX_BODY = 4 + MAX_METADATA + MAX_PAYLOAD
MAX_GOP_BYTES = 2 * 1024 * 1024
MAX_ACCESS_UNITS = 90
LIMITS = SimpleNamespace(width=3840, height=2160, nal_units=256, parameter_set_bytes=4096)
COMMON = {'schema_version', 'kind', 'session_id', 'serial_sha256', 'sequence', 'received_monotonic'}
EXTRAS = {'config': {'format_id', 'sps', 'pps', 'width', 'height', 'timescale'},
          'frame': {'format_id', 'rtp_timestamp', 'is_idr'}, 'error': {'code'}, 'closed': set()}


@dataclass(frozen=True)
class H264Record:
    metadata: dict
    received_monotonic: float
    payload: bytes = b''

    @property
    def kind(self):
        return self.metadata['kind']

    @property
    def wire_size(self):
        return 8 + len(self.payload) + len(json.dumps(self.metadata, separators=(',', ':')).encode())


def _parameter(value):
    _require(type(value) is str and 1 <= len(value) <= 5464, 'camera_h264_invalid')
    data = base64.b64decode(value, validate=True)
    _require(0 < len(data) <= 4096 and base64.b64encode(data).decode('ascii') == value, 'camera_h264_invalid')
    return data


def format_id(sps, pps):
    return hashlib.sha256(struct.pack('>I', len(sps)) + sps + struct.pack('>I', len(pps)) + pps).hexdigest()


class H264FrameDecoder:
    """One helper invocation; all corruption/replay/terminal events retire it."""
    def __init__(self, binding, *, monotonic=time.monotonic, host_uptime=_host_uptime):
        _require(type(binding) is CameraBinding, 'invalid_camera_binding')
        self.binding, self.clock, self.host_clock = binding, monotonic, host_uptime
        self.buffer = bytearray()
        self.sequence = self.stamp = self.clocks = self.configuration = self.rtp_timestamp = None
        self.needs_idr, self.closed = True, False

    def feed(self, chunk):
        _require(not self.closed, 'camera_stream_retired')
        try:
            _require(type(chunk) is bytes and 0 < len(chunk) <= 65536, 'camera_h264_invalid')
            self.buffer.extend(chunk)
            _require(len(self.buffer) <= MAX_BODY + 4 + 65536, 'camera_output_limit')
            records = []
            while len(self.buffer) >= 4:
                size = struct.unpack_from('>I', self.buffer)[0]
                _require(4 < size <= MAX_BODY, 'camera_output_limit')
                if len(self.buffer) < size + 4:
                    break
                body = bytes(self.buffer[4:size + 4]); del self.buffer[:size + 4]
                length = struct.unpack_from('>I', body)[0]
                _require(0 < length <= MAX_METADATA and length <= size - 4, 'camera_h264_invalid')
                value = json.loads(body[4:4 + length], object_pairs_hook=_object, parse_constant=_constant)
                record = self._record(value, body[4 + length:])
                records.append(record)
                if record.kind in ('error', 'closed'):
                    _require(not self.buffer, 'camera_stream_after_terminal')
                    self.closed = True
                    break
            return tuple(records)
        except Exception as error:
            self.closed = True; self.buffer.clear()
            if isinstance(error, CameraError):
                raise
            raise CameraError('camera_h264_invalid') from None

    def _record(self, value, payload):
        _require(type(value) is dict and type(value.get('kind')) is str and value['kind'] in EXTRAS,
                 'camera_h264_invalid')
        kind = value['kind']
        _require(set(value) == COMMON | EXTRAS[kind] and type(value['schema_version']) is int and
                 value['schema_version'] == 2, 'camera_h264_invalid')
        _require(value['session_id'] == self.binding.source_session_id and
                 value['serial_sha256'] == self.binding.serial_sha256, 'camera_source_changed')
        sequence, stamp = value['sequence'], value['received_monotonic']
        _require(type(sequence) is int and 0 < sequence < 2**64 and
                 (self.sequence is None or sequence > self.sequence), 'camera_frame_replayed')
        now, host = self.clock(), self.host_clock()
        _require(all(_finite(item) for item in (now, host, stamp)), 'camera_clock_invalid')
        age = host - stamp
        _require(0 <= age <= 2.5 and now >= age, 'camera_frame_stale')
        _require(self.stamp is None or stamp >= self.stamp, 'camera_frame_replayed')
        if self.clocks is not None:
            old_now, old_host = self.clocks
            _require(now >= old_now and host >= old_host and abs((now - old_now) - (host - old_host)) <= .25,
                     'camera_clock_invalid')
        if kind == 'config':
            _require(not payload and type(value['timescale']) is int and value['timescale'] == 90000 and
                     type(value['width']) is int and 0 < value['width'] <= 3840 and
                     type(value['height']) is int and 0 < value['height'] <= 2160, 'camera_h264_invalid')
            sps, pps = _parameter(value['sps']), _parameter(value['pps'])
            identity = format_id(sps, pps)
            _require(value['format_id'] == identity, 'camera_h264_invalid')
            parsed = _sps(sps, LIMITS)
            _require((parsed[1], parsed[2]) == (value['width'], value['height']), 'camera_h264_dimensions')
            pps_id = _pps(pps, {parsed[0]: parsed})
            _require(self.configuration is None or self.configuration.configuration_id != identity,
                     'camera_h264_config_replayed')
            self.configuration = AVCConfiguration(1, 90000, value['width'], value['height'], 4,
                (sps,), (pps,), identity, frozenset({pps_id}))
            self.needs_idr = True
        elif kind == 'frame':
            _require(self.configuration is not None and value['format_id'] == self.configuration.configuration_id,
                     'camera_h264_configuration_required')
            _require(0 < len(payload) <= MAX_PAYLOAD and type(value['is_idr']) is bool and
                     type(value['rtp_timestamp']) is int and 0 <= value['rtp_timestamp'] < 2**32,
                     'camera_h264_invalid')
            idr = _access_unit(payload, self.configuration, LIMITS)
            _require(idr == value['is_idr'] and (not self.needs_idr or idr), 'camera_h264_idr_required')
            _require(self.rtp_timestamp is None or 0 < (value['rtp_timestamp'] - self.rtp_timestamp) % 2**32 < 2**31,
                     'camera_frame_replayed')
            self.rtp_timestamp = value['rtp_timestamp']
            self.needs_idr = False
        else:
            _require(not payload, 'camera_h264_invalid')
            if kind == 'error':
                _require(type(value['code']) is str and value['code'] in HELPER_ERROR_CODES, 'camera_h264_invalid')
        self.sequence, self.stamp, self.clocks = sequence, stamp, (now, host)
        return H264Record(dict(value), now - age, payload)

    def finish(self):
        self.closed = True
        if self.buffer:
            self.buffer.clear()
            raise CameraError('camera_stream_truncated')


@dataclass
class _Viewer:
    started: float
    cursor: int | None = None
    pending: int | None = None
    format_id: str | None = None
    output_sequence: int = 0
    stream: str | None = None
    nonces: deque = field(default_factory=lambda: deque(maxlen=32))


class H264CameraProvider(DirectCameraProvider):
    configuration_flag = '--camera-h264-config-fd'

    def __init__(self, **kwargs):
        kwargs['subscriber_timeout'] = 8.0
        super().__init__(**kwargs)
        self.changed = threading.Condition(self.lock)
        self.frames, self.viewers = deque(), {}
        self.buffer_bytes = self.frame_index = 0
        self.configuration = None

    def _make_decoder(self):
        return H264FrameDecoder(self.configured_binding, monotonic=self.clock, host_uptime=self.host_clock)

    def _start(self, source, now):
        self.frames.clear(); self.viewers.clear()
        self.buffer_bytes = self.frame_index = 0
        self.configuration = None
        super()._start(source, now)

    def subscribe(self):
        with self.lock:
            subscription = super().subscribe()
            self.viewers[subscription['session_id']] = _Viewer(self.clock())
            return subscription

    def _trim(self, now):
        while self.frames and (self.buffer_bytes > MAX_GOP_BYTES or len(self.frames) > MAX_ACCESS_UNITS or
                now - self.frames[0][1].received_monotonic > 2.5):
            _, record = self.frames.popleft()
            self.buffer_bytes -= record.wire_size

    def _consume(self, process, epoch, chunk):
        with self.changed:
            if process is not self.process or epoch != self.epoch:
                return
            try:
                self._check(self.clock())
                if process is not self.process:
                    return
                for record in self.decoder.feed(chunk):
                    if record.kind in ('error', 'closed'):
                        self._stop('camera_' + record.metadata['code'] if record.kind == 'error' else 'camera_helper_closed')
                        return
                    if record.kind == 'config':
                        self.configuration = record
                        self.frames.clear(); self.buffer_bytes = 0
                    else:
                        self.frame_index += 1
                        self.frames.append((self.frame_index, record))
                        self.buffer_bytes += record.wire_size
                        self.frame, self.reason = record, 'available'
                        self._trim(self.clock())
                self.changed.notify_all()
            except Exception as error:
                self._stop(error.code if isinstance(error, CameraError) else 'camera_h264_invalid')

    def _viewer(self, session):
        _require(_uuid(session), 'camera_session_expired')
        self._check(self.clock())
        _require(self.process is not None and session in self.subscribers and session in self.viewers,
                 'camera_session_expired')
        return self.viewers[session]

    def heartbeat(self, session, nonce):
        with self.lock:
            viewer = self._viewer(session)
            _require(_uuid(nonce), 'invalid_camera_nonce')
            _require(nonce not in viewer.nonces, 'camera_heartbeat_replayed')
            viewer.nonces.append(nonce)
            self.subscribers[session] = now = self.clock()
            return {'session_id': session, 'printer_id': self.printer_id, 'nonce': nonce, 'server_monotonic': now}

    def open_stream(self, session):
        with self.lock:
            viewer = self._viewer(session)
            _require(viewer.stream is None, 'camera_stream_busy')
            viewer.stream = str(uuid.uuid4())
            return viewer.stream

    def status(self, session=None):
        with self.lock:
            now = self.clock(); self._check(now)
            valid = session is None or (_uuid(session) and session in self.subscribers)
            available = bool(valid and self.process is not None and self.frame is not None)
            return {'configured': not self.closed, 'available': available,
                'state': self.reason if valid else 'camera_subscription_expired',
                'source': 'printer_rtsps_h264', 'printer_id': self.printer_id,
                'buffer_bytes': self.buffer_bytes, 'buffer_access_units': len(self.frames)}

    def _packet(self, session, viewer, record):
        viewer.output_sequence += 1
        _require(viewer.output_sequence < 2**64, 'camera_stream_expired')
        value = {**record.metadata, 'session_id': session, 'printer_id': self.printer_id,
            'source_session_id': self.configured_binding.source_session_id,
            'sequence': viewer.output_sequence, 'received_monotonic': record.received_monotonic}
        metadata = json.dumps(value, separators=(',', ':'), allow_nan=False).encode()
        _require(len(metadata) <= MAX_METADATA, 'camera_output_limit')
        return struct.pack('>II', 4 + len(metadata) + len(record.payload), len(metadata)) + metadata + record.payload

    def next_record(self, session, stream, *, timeout=.25):
        _require(_finite(timeout) and timeout <= 1, 'invalid_camera_budget')
        deadline = time.monotonic() + timeout
        with self.changed:
            while True:
                viewer = self._viewer(session)
                _require(viewer.stream == stream and stream is not None, 'camera_stream_changed')
                self._trim(self.clock())
                identity = self.configuration.metadata['format_id'] if self.configuration else None
                if viewer.pending is not None:
                    pending = next((item for item in self.frames if item[0] == viewer.pending), None)
                    if pending is not None and identity == viewer.format_id:
                        viewer.cursor, viewer.pending = pending[0], None
                        return self._packet(session, viewer, pending[1])
                    viewer.cursor = viewer.pending = viewer.format_id = None
                if viewer.cursor is not None and viewer.format_id == identity and self.frames:
                    if viewer.cursor < self.frames[0][0] - 1:
                        viewer.cursor = None
                    else:
                        following = next((item for item in self.frames if item[0] > viewer.cursor), None)
                        if following is not None:
                            viewer.cursor = following[0]
                            return self._packet(session, viewer, following[1])
                elif viewer.format_id != identity:
                    viewer.cursor = None
                if viewer.cursor is None:
                    idr = next((item for item in reversed(self.frames) if item[1].metadata['is_idr']), None)
                    if idr is not None:
                        viewer.pending, viewer.format_id = idr[0], identity
                        return self._packet(session, viewer, self.configuration)
                    _require(self.clock() - viewer.started <= 15, 'camera_first_frame_timeout')
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                self.changed.wait(remaining)

    def release(self, session):
        with self.lock:
            self.viewers.pop(session, None)
            return super().release(session)

    def close_stream(self, session, stream):
        with self.lock:
            viewer = self.viewers.get(session)
            if viewer is not None and viewer.stream == stream:
                self.release(session)

    def _check(self, now):
        super()._check(now)
        for session in set(self.viewers) - self.subscribers.keys():
            self.viewers.pop(session, None)

    def _stop(self, reason):
        super()._stop(reason)
        self.frames.clear(); self.viewers.clear(); self.configuration = None
        self.buffer_bytes = 0
        self.changed.notify_all()


class ExclusiveCameraProvider:
    """Idle JPEG/H264 adapters sharing one exclusive upstream admission gate."""
    def __init__(self, jpeg, h264):
        self.jpeg, self.h264 = jpeg, h264
        self.lock = threading.RLock()
        self.closed = False

    @property
    def printer_id(self):
        return self.jpeg.printer_id

    @property
    def h264_live_available(self):
        # Feature availability is idle and never refreshes the observation.
        with self.h264.lock:
            if self.closed:
                return False
            try:
                self.h264._observe(self.h264.clock())
                return True
            except Exception:
                return False

    @property
    def cleanup_pending(self):
        return self.jpeg.cleanup_pending or self.h264.cleanup_pending

    def _subscribe(self, selected, other):
        with self.lock:
            _require(not self.closed, 'camera_unavailable')
            _require(not other.active, 'camera_busy')
            return selected.subscribe()

    def subscribe(self):
        return self._subscribe(self.jpeg, self.h264)

    def h264_subscribe(self):
        return self._subscribe(self.h264, self.jpeg)

    def latest(self, session):
        return self.jpeg.latest(session)

    def status(self, session=None):
        return self.jpeg.status(session)

    def release(self, session):
        return self.jpeg.release(session)

    def h264_heartbeat(self, session, nonce):
        return self.h264.heartbeat(session, nonce)

    def h264_open_stream(self, session):
        return self.h264.open_stream(session)

    def h264_next(self, session, stream, *, timeout=.25):
        return self.h264.next_record(session, stream, timeout=timeout)

    def h264_close_stream(self, session, stream):
        return self.h264.close_stream(session, stream)

    def h264_release(self, session):
        return self.h264.release(session)

    def close(self):
        with self.lock:
            self.closed = True
            try:
                self.jpeg.close()
            finally:
                self.h264.close()
