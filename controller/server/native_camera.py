"""Camera source selected only by fresh authenticated native printer reports.

No HTTP input, saved diagnostic file or image establishes the printer identity.
Construction and report handling never start a viewer or read a credential.
"""
from __future__ import annotations

import hashlib
import math
from pathlib import Path
import threading
import time
from urllib.parse import urlsplit

from .camera import CameraBinding
from .direct_camera import DirectCameraProvider, DirectCameraSource
from .camera_h264 import ExclusiveCameraProvider, H264CameraProvider


def valid_camera_url(value, host):
    if (type(value) is not str or len(value.encode('utf-8')) > 512 or
            not all(33 <= ord(c) <= 126 for c in value) or
            not value.startswith((f'rtsps://{host}/', f'rtsps://{host}:322/'))):
        return False
    try:
        url = urlsplit(value)
        return (url.scheme == 'rtsps' and url.hostname == host and url.port in (None, 322) and
                url.username is None and url.password is None and not url.fragment and
                0 < len(url.path.encode()) <= 256 and url.path.startswith('/') and
                '%0a' not in url.path.lower() and '%0d' not in url.path.lower())
    except ValueError:
        return False


class NativeCameraRegistry:
    """One source epoch and at most one producer, including delayed cleanup."""
    def __init__(self, service, worker, *, provider_factory=DirectCameraProvider,
                 h264_factory=H264CameraProvider, monotonic=time.monotonic):
        self.service, self.factory, self.clock = service, provider_factory, monotonic
        self.host, self.serial = worker['reports']['host'], worker['expectedPrinterSerial']
        self.serial_sha = hashlib.sha256(self.serial.encode()).hexdigest()
        # Managed installations already have a stable printer id. Preserve
        # it so the camera lease matches the printer shown by status.
        self.printer_id = worker.get('printer_id', 'lan-' + self.serial_sha)
        self.executable = Path(worker['lan_print']['executable'])
        self.executable_sha = worker['lan_print']['executable_sha256']
        qualification = worker.get('camera_h264_qualified_sha256')
        if qualification is not None and (type(qualification) is not str or qualification != self.executable_sha or
                len(qualification) != 64 or any(c not in '0123456789abcdef' for c in qualification)):
            raise ValueError('native_camera_helper_unqualified')
        self.h264_factory = h264_factory if qualification is not None else None
        self.lock = threading.RLock()
        self.owner = self.endpoint = self.source = self.provider = self.retiring = None
        self.closed = False

    def _detach(self):
        with self.lock:
            provider, self.provider = self.provider, None
            self.source = None
            if provider is not None:
                # A replacement cannot have been attached while retirement is
                # pending, so there is never a second untracked producer.
                assert self.retiring is None
                self.retiring = provider
        if provider is not None:
            with self.service.lock:
                if self.service.camera is provider:
                    self.service.camera = None

    def _reap(self):
        with self.lock:
            retiring = self.retiring
        if retiring is None:
            return True
        # Never hold the registry/service lock while the producer's watchdog
        # or child cleanup may call its observation callback.
        retiring.close()
        if retiring.cleanup_pending:
            return False
        with self.lock:
            if self.retiring is retiring:
                self.retiring = None
        return True

    def begin(self, session, serial_sha):
        if serial_sha != self.serial_sha:
            raise ValueError('native_camera_identity_changed')
        self._detach()
        with self.lock:
            self.owner, self.endpoint = session, None
        self._reap()

    def observe(self):
        with self.lock:
            return None if self.closed else self.source

    def receive(self, session, report, receipt):
        with self.lock:
            if self.closed or session != self.owner:
                return
            if receipt.serial_sha256 != self.serial_sha or receipt.session_id != session:
                raise ValueError('native_camera_identity_changed')
            now, stamp = self.clock(), receipt.received_uptime
            if (type(stamp) not in (int, float) or not math.isfinite(stamp) or
                    not math.isfinite(now) or not 0 <= now - stamp <= 15):
                raise ValueError('native_camera_report_stale')
            old = self.source
            if old is not None and (receipt.sequence <= old.sequence or stamp < old.observed_monotonic):
                raise ValueError('native_camera_report_reordered')
            endpoint = self.endpoint
            if 'ipcam' in report:
                ipcam = report['ipcam']
                if type(ipcam) is not dict:
                    endpoint = None
                elif 'rtsp_url' in ipcam:
                    value = ipcam['rtsp_url']
                    endpoint = value if valid_camera_url(value, self.host) else None
            changed = endpoint != self.endpoint
            self.endpoint = endpoint
        if changed or endpoint is None:
            self._detach()
        reaped = self._reap()
        if endpoint is None or not reaped:
            return
        with self.lock:
            if self.closed or self.owner != session or self.endpoint != endpoint:
                return
            binding = CameraBinding(self.printer_id, self.serial_sha, session)
            self.source = DirectCameraSource(binding=binding, host=self.host, serial=self.serial,
                camera_url=endpoint, sequence=receipt.sequence, observed_monotonic=stamp)
            if self.provider is None:
                arguments = dict(binding=binding, executable=self.executable,
                    executable_sha256=self.executable_sha, observe_source=self.observe, monotonic=self.clock)
                provider = self.factory(**arguments)
                if self.h264_factory is not None:
                    provider = ExclusiveCameraProvider(provider, self.h264_factory(**arguments))
                self.provider = provider
            else:
                provider = self.provider
        with self.service.lock:
            with self.lock:
                if self.provider is provider and self.owner == session and not self.closed:
                    self.service.camera = provider

    def disconnect(self, session):
        with self.lock:
            if session != self.owner:
                return
            self.owner = self.endpoint = None
        self._detach()
        self._reap()

    def close(self):
        with self.lock:
            self.closed = True
            self.owner = self.endpoint = None
        self._detach()
        self._reap()
