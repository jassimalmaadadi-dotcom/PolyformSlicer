"""Opt-in direct RTSPS camera adapter for the signed credential-owning helper.

Construction is idle. Only an authenticated subscription launches the pinned
helper, using anonymous configuration/media pipes. Python never receives an
access code. Source evidence comes exclusively from trusted native report
startup; no HTTP caller supplies an endpoint or source identity.
"""
from __future__ import annotations

from dataclasses import dataclass
import hashlib
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import selectors
import stat
import struct
import subprocess
import threading
import time
from urllib.parse import urlsplit
import uuid

from .camera import CameraBinding, CameraError, CameraFrame, _jpeg_end
from .report_stream import _host_uptime


MAX_JPEG = 65536
MAX_METADATA = 2048
MAX_BODY = 4 + MAX_METADATA + MAX_JPEG
HELPER_ERROR_CODES = frozenset({
    "invalid_configuration", "credential_unavailable", "invalid_credential",
    "trust_unavailable", "tls_rejected", "network_unavailable",
    "authentication_rejected", "protocol_rejected", "connection_timeout",
    "first_frame_timeout", "frame_stale", "output_unavailable", "cancelled",
    "unsupported_video", "source_changed", "camera_busy",
})


def _require(value, code="camera_stream_invalid"):
    if not value:
        raise CameraError(code)


def _finite(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def _uuid(value):
    try:
        return type(value) is str and str(uuid.UUID(value)) == value
    except (ValueError, TypeError, AttributeError):
        return False


def _object(pairs):
    value = {}
    for key, item in pairs:
        _require(key not in value)
        value[key] = item
    return value


def _constant(_):
    raise CameraError("camera_stream_invalid")


def _endpoint(host, url):
    try:
        address = ipaddress.ip_address(host)
        _require(type(host) is str and str(address) == host and address.version == 4 and
                 not address.is_loopback and not address.is_multicast and not address.is_unspecified and
                 (address.is_private or address.is_link_local), "camera_source_unavailable")
        _require(type(url) is str and 1 <= len(url) <= 512 and
                 all(33 <= ord(c) <= 126 for c in url) and
                 (url.startswith("rtsps://" + host + "/") or url.startswith("rtsps://" + host + ":322/")),
                 "camera_source_unavailable")
        parts = urlsplit(url)
        _require(parts.scheme == "rtsps" and parts.hostname == host and parts.port in (None, 322) and
                 parts.username is None and parts.password is None and not parts.fragment and
                 parts.path.startswith("/") and len(parts.path) <= 256 and
                 re.search(r"%0[ad]", parts.path, re.IGNORECASE) is None, "camera_source_unavailable")
    except (ValueError, TypeError, AttributeError):
        raise CameraError("camera_source_unavailable") from None


@dataclass(frozen=True)
class DirectCameraSource:
    """A cached authenticated report observation; rereads never restamp it."""
    binding: CameraBinding
    host: str
    serial: str
    camera_url: str
    sequence: int
    observed_monotonic: float


@dataclass(frozen=True)
class _WireEvent:
    kind: str
    sequence: int
    received_monotonic: float
    jpeg: bytes = b""
    width: int = 0
    height: int = 0
    code: str | None = None


class DirectCameraFrameDecoder:
    """Bounded private pipe framing, identity, original age and cadence checks.

    One instance is one helper invocation. Any malformed, replayed, late or
    terminal event permanently retires it. No frame bytes are logged or saved.
    """
    def __init__(self, binding, *, monotonic=time.monotonic, host_uptime=_host_uptime):
        _require(type(binding) is CameraBinding, "invalid_camera_binding")
        self.binding, self.clock, self.host_clock = binding, monotonic, host_uptime
        self.buffer = bytearray()
        self.last_sequence = self.last_stamp = self.last_frame_stamp = None
        self.last_clocks = None
        self.closed = False

    def feed(self, chunk):
        _require(not self.closed, "camera_stream_retired")
        try:
            _require(type(chunk) is bytes and 0 < len(chunk) <= 65536)
            self.buffer.extend(chunk)
            _require(len(self.buffer) <= MAX_BODY + 4 + 65536, "camera_output_limit")
            events = []
            while len(self.buffer) >= 4:
                size = struct.unpack_from(">I", self.buffer)[0]
                _require(4 < size <= MAX_BODY, "camera_output_limit")
                if len(self.buffer) < size + 4:
                    break
                body = bytes(self.buffer[4:size + 4]); del self.buffer[:size + 4]
                metadata_size = struct.unpack_from(">I", body)[0]
                _require(0 < metadata_size <= MAX_METADATA and metadata_size <= size - 4)
                metadata = json.loads(body[4:4 + metadata_size], object_pairs_hook=_object,
                                      parse_constant=_constant)
                event = self._event(metadata, body[4 + metadata_size:])
                events.append(event)
                if event.kind != "frame":
                    _require(not self.buffer, "camera_stream_after_terminal")
                    self.closed = True
                    break
            return tuple(events)
        except CameraError:
            self.closed = True; self.buffer.clear()
            raise
        except (ValueError, TypeError, KeyError, OverflowError, RecursionError, OSError):
            self.closed = True; self.buffer.clear()
            raise CameraError("camera_stream_invalid") from None

    def _event(self, value, jpeg):
        keys = {"schema_version", "kind", "session_id", "serial_sha256", "sequence", "received_monotonic"}
        _require(type(value) is dict and set(value) == keys | ({"code"} if value.get("kind") == "error" else set()))
        _require(type(value["schema_version"]) is int and value["schema_version"] == 1)
        kind, sequence, stamp = value["kind"], value["sequence"], value["received_monotonic"]
        _require(kind in {"frame", "error", "closed"} and value["session_id"] == self.binding.source_session_id and
                 value["serial_sha256"] == self.binding.serial_sha256, "camera_source_changed")
        _require(type(sequence) is int and 0 <= sequence < 2**64 and (kind != "frame" or sequence > 0) and
                 (self.last_sequence is None or sequence > self.last_sequence), "camera_frame_replayed")
        now, host = self.clock(), self.host_clock()
        _require(all(_finite(x) for x in (stamp, now, host)), "camera_clock_invalid")
        age = host - stamp
        _require(0 <= age <= 2.5 and now >= age, "camera_frame_stale")
        if self.last_clocks is not None:
            old_now, old_host = self.last_clocks
            _require(now >= old_now and host >= old_host and abs((now - old_now) - (host - old_host)) <= .25,
                     "camera_clock_invalid")
        _require(self.last_stamp is None or stamp >= self.last_stamp, "camera_frame_replayed")
        width = height = 0
        code = None
        if kind == "frame":
            _require(0 < len(jpeg) <= MAX_JPEG, "camera_output_limit")
            _require(self.last_frame_stamp is None or stamp - self.last_frame_stamp >= 1.0 - 1e-6,
                     "camera_frame_cadence")
            result = _jpeg_end(jpeg, 640 * 360)
            _require(result is not None and result[0] == len(jpeg), "malformed_camera_frame")
            _, width, height = result
            _require(width <= 640 and height <= 360, "camera_frame_dimensions")
            self.last_frame_stamp = stamp
        else:
            _require(not jpeg)
            if kind == "error":
                code = value["code"]
                _require(type(code) is str and code in HELPER_ERROR_CODES)
        self.last_sequence, self.last_stamp, self.last_clocks = sequence, stamp, (now, host)
        return _WireEvent(kind, sequence, now - age, jpeg, width, height, code)

    def finish(self):
        if self.buffer:
            self.closed = True; self.buffer.clear()
            raise CameraError("camera_stream_truncated")
        self.closed = True


class DirectCameraProvider:
    """One helper/RTSPS source shared by at most two independent viewer leases.

    Only subscribe starts a helper. Failed sessions never retry themselves;
    a later explicit subscribe may create a new media epoch after cleanup.
    Trusted startup replaces this provider when the report source epoch changes.
    """
    configuration_flag = "--camera-config-fd"

    def _make_decoder(self):
        return DirectCameraFrameDecoder(self.configured_binding, monotonic=self.clock, host_uptime=self.host_clock)

    def __init__(self, *, binding, executable, executable_sha256, observe_source,
                 process_factory=subprocess.Popen, monotonic=time.monotonic,
                 host_uptime=_host_uptime, thread_factory=threading.Thread,
                 source_age=15.0, frame_age=2.5, first_frame_timeout=15.0,
                 subscriber_timeout=15.0, session_timeout=600.0):
        _require(type(binding) is CameraBinding, "invalid_camera_binding")
        _require(callable(observe_source) and callable(process_factory) and callable(monotonic) and
                 callable(host_uptime) and callable(thread_factory), "invalid_camera_configuration")
        budgets = ((source_age, 15), (frame_age, 2.5), (first_frame_timeout, 15),
                   (subscriber_timeout, 15), (session_timeout, 600))
        _require(all(_finite(value) and 0 < value <= maximum for value, maximum in budgets), "invalid_camera_budget")
        _require(type(executable_sha256) is str and re.fullmatch(r"[0-9a-f]{64}", executable_sha256) is not None,
                 "camera_helper_unqualified")
        self.configured_binding = binding
        self.executable, self.expected_hash = Path(executable), executable_sha256
        _require(self.executable.is_absolute(), "camera_helper_unqualified")
        self.observe_source, self.process_factory, self.clock = observe_source, process_factory, monotonic
        self.host_clock, self.thread_factory = host_uptime, thread_factory
        self.source_age, self.frame_age = source_age, frame_age
        self.first_timeout, self.subscriber_timeout, self.session_timeout = first_frame_timeout, subscriber_timeout, session_timeout
        self.lock = threading.RLock()
        self.process = self.retired = self.media_fd = self.cancelled = None
        self.reader = self.watcher = self.decoder = None
        self.source_identity = self.observation = self.frame = self.epoch = None
        self.subscribers = {}
        self.started = 0.0
        self.reason = "not_started"
        self.closed = False

    @property
    def printer_id(self):
        return self.configured_binding.printer_id

    @property
    def cleanup_pending(self):
        """True until a retired helper has actually exited.

        Native startup must retain a closed provider and refuse replacement
        while this is true, including across report/endpoint epoch changes.
        Reading this property never launches or signals a process.
        """
        with self.lock:
            if self.retired is None:
                return False
            try:
                return self.retired.poll() is None
            except Exception:
                return True

    @property
    def active(self):
        """Read-only arbitration; construction/status never launches a helper."""
        with self.lock:
            return self.process is not None or self.cleanup_pending

    def _verify(self):
        try:
            path = self.executable
            _require(path.resolve(strict=True) == path, "camera_helper_unqualified")
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
            with os.fdopen(fd, "rb") as stream:
                before = os.fstat(stream.fileno())
                _require(stat.S_ISREG(before.st_mode) and before.st_uid in (0, os.geteuid()) and
                         before.st_mode & 0o111 and not before.st_mode & 0o022 and
                         0 < before.st_size <= 64 << 20, "camera_helper_unqualified")
                digest = hashlib.sha256()
                while data := stream.read(65536):
                    digest.update(data)
                after, named = os.fstat(stream.fileno()), path.stat()
                attributes = ("st_dev", "st_ino", "st_size", "st_mtime_ns", "st_ctime_ns")
                _require(all(getattr(before, key) == getattr(after, key) for key in attributes) and
                         (named.st_dev, named.st_ino) == (after.st_dev, after.st_ino) and
                         digest.hexdigest() == self.expected_hash, "camera_helper_unqualified")
        except (OSError, RuntimeError):
            raise CameraError("camera_helper_unqualified") from None

    def _observe(self, now):
        try:
            source = self.observe_source()
        except Exception:
            raise CameraError("camera_source_unavailable") from None
        _require(type(source) is DirectCameraSource, "camera_source_unavailable")
        _require(source.binding == self.configured_binding, "camera_source_changed")
        _require(type(source.serial) is str and re.fullmatch(r"[A-Z0-9]{10,32}", source.serial) is not None and
                 hashlib.sha256(source.serial.encode()).hexdigest() == source.binding.serial_sha256,
                 "camera_source_changed")
        _endpoint(source.host, source.camera_url)
        _require(type(source.sequence) is int and source.sequence > 0 and _finite(source.observed_monotonic) and
                 0 <= now - source.observed_monotonic <= self.source_age, "camera_source_unavailable")
        identity = (source.host, source.serial, source.camera_url, source.binding)
        _require(self.source_identity is None or self.source_identity == identity, "camera_source_changed")
        old = self.observation
        if old is not None:
            _require(source.sequence >= old.sequence and source.observed_monotonic >= old.observed_monotonic and
                     (source.sequence != old.sequence or source == old) and
                     (source.sequence == old.sequence or source.observed_monotonic > old.observed_monotonic),
                     "camera_source_reordered")
        self.source_identity, self.observation = identity, source
        return source

    def subscribe(self):
        with self.lock:
            _require(not self.closed, "camera_unavailable")
            now = self.clock()
            _require(_finite(now), "camera_clock_invalid")
            if self.retired is not None:
                _require(self.retired.poll() is not None, "camera_cleanup_pending")
                self.retired = None
            # Do not hide a terminal error by starting again inside this request.
            # A subsequent explicit Play may start a new epoch after cleanup.
            if self.process is not None:
                self._check(now)
                _require(self.process is not None, self.reason)
            source = self._observe(now)
            if self.process is None:
                self._start(source, now)
            _require(len(self.subscribers) < 2, "camera_viewer_limit")
            session = str(uuid.uuid4())
            self.subscribers[session] = now
            return {"session_id": session, "printer_id": self.printer_id, "state": self.reason}

    def _start(self, source, now):
        self._verify()
        descriptors, process = [], None
        try:
            config_r, config_w = os.pipe(); descriptors.extend((config_r, config_w))
            media_r, media_w = os.pipe(); descriptors.extend((media_r, media_w))
            configuration = json.dumps({"schema_version": 1, "host": source.host, "serial": source.serial,
                "camera_url": source.camera_url, "source_session_id": source.binding.source_session_id},
                separators=(",", ":"), allow_nan=False).encode()
            _require(len(configuration) <= 4096, "invalid_camera_configuration")
            _require(os.write(config_w, configuration) == len(configuration), "camera_start_failed")
            os.close(config_w); descriptors.remove(config_w)
            environment = {key: os.environ[key] for key in ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG")
                           if key in os.environ and (key != "HOME" or os.environ[key])}
            environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
            process = self.process_factory([str(self.executable), self.configuration_flag, str(config_r),
                "--camera-fd", str(media_w)], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, pass_fds=(config_r, media_w), shell=False,
                close_fds=True, start_new_session=True, env=environment)
            _require(process.stdin is not None, "camera_start_failed")
            for fd in (config_r, media_w):
                os.close(fd); descriptors.remove(fd)
            os.set_blocking(media_r, False)
            self.process, self.media_fd, self.started = process, media_r, now
            descriptors.remove(media_r)
            self.frame, self.epoch = None, str(uuid.uuid4())
            self.decoder = self._make_decoder()
            self.reason, self.cancelled = "awaiting_frame", threading.Event()
            self.reader = self.thread_factory(target=self._read, args=(process, self.epoch, self.cancelled, media_r), daemon=True)
            self.watcher = self.thread_factory(target=self._watch, args=(self.epoch, self.cancelled), daemon=True)
            # First lease is installed by subscribe immediately after this call.
            # Threads acquire the provider lock before checking its leases.
            self.reader.start(); self.watcher.start()
        except Exception:
            if self.process is process and process is not None:
                self._stop("camera_start_failed")
            elif process is not None:
                self._reap(process)
            self.reason = "camera_cleanup_pending" if self.retired is not None else "camera_start_failed"
            raise CameraError("camera_unavailable") from None
        finally:
            for fd in descriptors:
                try:
                    os.close(fd)
                except OSError:
                    pass

    def _check(self, now):
        if self.process is None:
            return
        try:
            _require(_finite(now) and now >= self.started, "camera_clock_invalid")
            self._observe(now)
            self.subscribers = {key: value for key, value in self.subscribers.items()
                                if 0 <= now - value <= self.subscriber_timeout}
            _require(bool(self.subscribers), "camera_no_subscribers")
            _require(self.process.poll() is None, "camera_helper_exited")
            _require(now - self.started <= self.session_timeout, "camera_session_expired")
            _require(self.frame is not None or now - self.started <= self.first_timeout, "camera_first_frame_timeout")
            _require(self.frame is None or 0 <= now - self.frame.received_monotonic <= self.frame_age, "camera_frame_stale")
        except CameraError as error:
            self._stop(error.code)
        except Exception:
            self._stop("camera_unavailable")

    def _consume(self, process, epoch, chunk):
        with self.lock:
            if process is not self.process or epoch != self.epoch:
                return
            try:
                self._check(self.clock())
                if process is not self.process:
                    return
                for event in self.decoder.feed(chunk):
                    if event.kind != "frame":
                        self._stop("camera_" + event.code if event.kind == "error" else "camera_helper_closed")
                        return
                    self.frame, self.reason = event, "available"
            except CameraError as error:
                self._stop(error.code)
            except Exception:
                self._stop("camera_stream_invalid")

    def _read(self, process, epoch, cancelled, media_fd):
        selector = None
        try:
            selector = selectors.DefaultSelector()
            selector.register(media_fd, selectors.EVENT_READ)
            while not cancelled.is_set():
                for _, _ in selector.select(.1):
                    # Stop closes the FD under this same lock. Never read an
                    # old numeric FD after close/reuse by a replacement source.
                    with self.lock:
                        if (cancelled.is_set() or process is not self.process or
                                epoch != self.epoch or media_fd != self.media_fd):
                            return
                        try:
                            chunk = os.read(media_fd, 65536)
                        except BlockingIOError:
                            continue
                        if not chunk:
                            self.decoder.finish()
                            self._stop("camera_helper_closed")
                            return
                        self._consume(process, epoch, chunk)
        except Exception as error:
            with self.lock:
                if process is self.process and epoch == self.epoch:
                    self._stop(error.code if isinstance(error, CameraError) else "camera_stream_invalid")
        finally:
            if selector is not None:
                selector.close()

    def _watch(self, epoch, cancelled):
        while not cancelled.wait(.1):
            with self.lock:
                if epoch != self.epoch:
                    return
                self._check(self.clock())

    def latest(self, subscription):
        _require(_uuid(subscription), "camera_session_expired")
        with self.lock:
            now = self.clock()
            was_current = subscription in self.subscribers
            self._check(now)
            if self.process is None or subscription not in self.subscribers:
                if was_current and self.reason == "camera_source_changed":
                    raise CameraError("camera_source_changed")
                raise CameraError("camera_session_expired")
            self.subscribers[subscription] = now
            _require(self.frame is not None, "camera_not_ready")
            frame = self.frame
            return CameraFrame(subscription, self.printer_id, frame.sequence,
                int(math.ceil(max(0, now - frame.received_monotonic) * 1000)), frame.jpeg, frame.width, frame.height)

    def status(self, subscription=None):
        with self.lock:
            now = self.clock(); self._check(now)
            valid = subscription is None or (_uuid(subscription) and subscription in self.subscribers)
            available = bool(valid and self.process is not None and self.frame is not None)
            return {"configured": not self.closed, "available": available,
                "state": self.reason if valid else "camera_subscription_expired", "epoch": self.epoch,
                "sequence": self.frame.sequence if available else None,
                "frame_age_seconds": round(now - self.frame.received_monotonic, 3) if available else None,
                "width": self.frame.width if available else None, "height": self.frame.height if available else None,
                "source": "printer_rtsps", "target_fps": 1, "printer_id": self.printer_id,
                "serial_sha256": self.configured_binding.serial_sha256,
                "source_session_id": self.configured_binding.source_session_id}

    def release(self, subscription):
        if not _uuid(subscription):
            return False
        with self.lock:
            existed = subscription in self.subscribers
            self.subscribers.pop(subscription, None)
            if existed and not self.subscribers:
                self._stop("stopped")
            return existed

    def _reap(self, process):
        try:
            # This pipe is EOF-only, never a command channel. It also releases
            # the camera if the controller process dies without running close.
            if process.stdin is not None:
                process.stdin.close()
            if process.poll() is None:
                try:
                    # The helper's final TEARDOWN has a one-second deadline.
                    # Give its bounded cleanup time to finish before TERM.
                    process.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    process.terminate()
            try:
                process.wait(timeout=.5)
            except subprocess.TimeoutExpired:
                process.kill(); process.wait(timeout=.5)
        except (OSError, subprocess.TimeoutExpired):
            self.retired = process

    def _stop(self, reason):
        process, media_fd = self.process, self.media_fd
        self.process = self.media_fd = self.frame = self.decoder = None
        self.subscribers.clear(); self.reason = reason
        if self.cancelled is not None:
            self.cancelled.set()
        if media_fd is not None:
            try:
                os.close(media_fd)
            except OSError:
                pass
        if process is not None:
            self._reap(process)
        if self.retired is not None:
            self.reason = "camera_cleanup_pending"

    def stop(self):
        with self.lock:
            self._stop("stopped")
            if self.retired is not None and self.retired.poll() is not None:
                self.retired = None

    def close(self):
        with self.lock:
            self.closed = True
            self._stop("stopped")
