"""Private, read-only macOS subscriber IPC. No HTTP enrollment or actuation.

Trusted startup owns the executable pin and explicit endpoint. The child verifies
vendor TLS/serial identity and MQTT subscription before emitting subscribed.
Every report retains the child's original age and bytes. EOF, cancellation,
malformed framing or a session change retires the sink; nothing replays reports.
"""
from __future__ import annotations

import hashlib
import ipaddress
import json
import math
import os
from pathlib import Path
import selectors
import signal
import stat
import struct
import subprocess
import time
import uuid

from .task_observation import TaskStreamReceipt

MAX_REPORT = 256 * 1024
MAX_METADATA = 2048
MAX_FRAME = MAX_REPORT + MAX_METADATA + 4
ERROR_CODES = frozenset({"disabled", "invalid_configuration", "credential_unavailable", "invalid_credential",
    "trust_unavailable", "tls_rejected", "network_unavailable", "authentication_rejected", "subscription_rejected",
    "protocol_rejected", "connection_timeout", "authentication_timeout", "subscription_timeout",
    "keepalive_timeout", "output_unavailable", "cancelled"})

# Trusted domain errors only. Never pass arbitrary exception strings or report
# content to diagnostics. A retired selection is an expected invalidation and
# can obtain a new authenticated stream; malformed/replayed reports cannot.
MOTION_CONSUMER_CODES = frozenset({"motion_runtime_session_retired", "motion_report_disconnected",
    "motion_report_binding_changed", "motion_report_stale", "motion_report_invalid",
    "motion_report_replayed", "motion_report_reordered"})


class ReportStreamError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def _require(value, code="report_stream_invalid"):
    if not value:
        raise ReportStreamError(code)


def _object(pairs):
    result = {}
    for key, value in pairs:
        _require(key not in result)
        result[key] = value
    return result


def _finite(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def _host_uptime():
    # Swift ProcessInfo.systemUptime uses host uptime. Apple's Python 3.9
    # monotonic() has a process-relative origin, so it cannot be compared to
    # the child's timestamp directly. Never substitute current receipt time.
    return time.clock_gettime(time.CLOCK_UPTIME_RAW)


class ReportFrameDecoder:
    """One child invocation, one authenticated subscription, bounded frames.

    sink_factory(session_id, serial_sha256) returns an object implementing
    receive(original_bytes, TaskStreamReceipt) and disconnect(). The factory
    must create NEW providers, never reattach an old session after reconnect.
    """
    def __init__(self, serial_sha256, sink_factory, *, wall=time.time, monotonic=time.monotonic, host_uptime=_host_uptime):
        _require(type(serial_sha256) is str and len(serial_sha256) == 64
                 and all(c in "0123456789abcdef" for c in serial_sha256))
        self.serial, self.factory, self.wall, self.clock = serial_sha256, sink_factory, wall, monotonic
        self.host_clock = host_uptime
        self._buffer, self._sink, self._session = bytearray(), None, None
        self._last, self._closed, self.reason = None, False, None

    @property
    def subscribed(self):
        return self._sink is not None and not self._closed

    def close(self, reason="report_stream_closed"):
        if self._closed:
            return
        self._closed = True; self.reason = reason; self._buffer.clear()
        sink, self._sink = self._sink, None
        if sink is not None:
            try:
                sink.disconnect()
            except Exception:
                pass  # A failed consumer cannot keep this source usable.

    def eof(self):
        truncated = bool(self._buffer)
        self.close("report_stream_truncated" if truncated else "report_stream_ended")
        if truncated:
            raise ReportStreamError("report_stream_truncated")

    def feed(self, chunk):
        _require(not self._closed, "report_stream_closed")
        try:
            _require(type(chunk) is bytes and 0 < len(chunk) <= 65536)
            self._buffer.extend(chunk)
            _require(len(self._buffer) <= MAX_FRAME + 4 + 65536, "report_stream_frame_limit")
            while len(self._buffer) >= 4:
                length = struct.unpack_from(">I", self._buffer)[0]
                _require(4 < length <= MAX_FRAME, "report_stream_frame_limit")
                if len(self._buffer) < length + 4:
                    break
                frame = bytes(self._buffer[4:length + 4]); del self._buffer[:length + 4]
                metadata_length = struct.unpack_from(">I", frame)[0]
                _require(0 < metadata_length <= MAX_METADATA and metadata_length <= length - 4)
                metadata = json.loads(frame[4:4 + metadata_length], object_pairs_hook=_object,
                    parse_constant=lambda _: (_ for _ in ()).throw(ReportStreamError("report_stream_invalid")))
                trailing = bool(self._buffer)
                self._accept(metadata, frame[4 + metadata_length:])
                if self._closed:
                    _require(not trailing, "report_stream_after_terminal")
                    break
        except (ValueError, TypeError, KeyError, OverflowError, RecursionError) as error:
            code = error.code if isinstance(error, ReportStreamError) else "report_stream_invalid"
            self.close(code)
            raise ReportStreamError(code) from None
        except Exception:
            self.close("report_stream_consumer_failed")
            raise ReportStreamError("report_stream_consumer_failed") from None

    def _accept(self, event, payload):
        required = {"schema_version", "kind", "session_id", "serial_sha256", "sequence", "received_at", "received_monotonic"}
        _require(type(event) is dict and set(event) == required | ({"code"} if event.get("kind") == "error" else set()))
        _require(type(event["schema_version"]) is int and event["schema_version"] == 1)
        kind, session, sequence = event["kind"], event["session_id"], event["sequence"]
        _require(kind in {"subscribed", "report", "disconnected", "error"})
        _require(type(session) is str and str(uuid.UUID(session)) == session)
        _require(event["serial_sha256"] == self.serial and type(sequence) is int and sequence >= 0)
        wall, mono = event["received_at"], event["received_monotonic"]
        now, uptime, host = self.wall(), self.clock(), self.host_clock()
        _require(all(_finite(v) for v in (wall, mono, now, uptime, host)))
        age = host - mono
        _require(0 <= now - wall <= 5 and 0 <= age <= 5
                 and abs((now - wall) - age) <= .25, "report_stream_stale")
        # Normalize only the clock origin; preserve original transport age.
        received_uptime = uptime - age
        _require(received_uptime >= 0, "report_stream_stale")
        if self._last is not None:
            _require(session == self._session and sequence > self._last[0]
                     and wall >= self._last[1] and mono >= self._last[2], "report_stream_order_changed")
        if kind == "subscribed":
            _require(self._session is None and sequence == 0 and not payload)
            self._session = session
            self._sink = self.factory(session, self.serial)
            _require(callable(getattr(self._sink, "receive", None)) and callable(getattr(self._sink, "disconnect", None)))
        elif kind == "report":
            _require(self.subscribed and session == self._session and sequence > 0 and 0 < len(payload) <= MAX_REPORT)
            try:
                self._sink.receive(payload, TaskStreamReceipt(session, self.serial, sequence, wall, received_uptime))
            except Exception as error:
                # Domain validation failures are not malformed IPC. Keep one
                # fixed category without logging payloads or exception text.
                from .motion_control import MotionError
                if type(error) is MotionError and error.code in MOTION_CONSUMER_CODES:
                    raise ReportStreamError("report_" + error.code) from None
                raise ReportStreamError("report_stream_consumer_failed") from None
        else:
            _require(not payload and (self._session is not None or (kind == "error" and sequence == 0)))
            if kind == "error":
                _require(event["code"] in ERROR_CODES)
            self.close("report_" + event["code"] if kind == "error" else "report_disconnected")
        self._last = (sequence, wall, mono)


class MacReportSubscriber:
    """Explicit single connection. No retry, new credentials or service install.

    Preferred credentials already belong to our own macOS Keychain service.
    A caller may provide a short-lived private credential pipe only when that
    owner-authorized provisioning path exists; never pass credentials in argv.
    """
    def __init__(self, executable, executable_sha256, *, host, serial, enabled=False,
                 request_initial_status=False, credential_source="keychain", status_refresh_seconds=None, owner_helper=False):
        _require(type(enabled) is bool and type(request_initial_status) is bool)
        _require(type(serial) is str and 1 <= len(serial) <= 63 and serial.isascii() and serial.isalnum())
        try:
            address = ipaddress.ip_address(host)
        except (TypeError, ValueError):
            raise ReportStreamError("report_endpoint_invalid") from None
        _require(not address.is_loopback and not address.is_multicast and not address.is_unspecified
                 and (address.is_private or address.is_link_local), "report_endpoint_invalid")
        _require(credential_source in {"keychain", "pipe"})
        _require(status_refresh_seconds is None or (enabled and request_initial_status and
            type(status_refresh_seconds) is int and 3 <= status_refresh_seconds <= 300), "report_refresh_invalid")
        _require(type(executable_sha256) is str and len(executable_sha256) == 64
                 and all(c in "0123456789abcdef" for c in executable_sha256))
        self.executable, self.expected_hash = Path(executable), executable_sha256
        configuration = dict(schema_version=1, enabled=enabled, host=str(address), serial=serial,
            credential_source=credential_source, request_initial_status=request_initial_status)
        if status_refresh_seconds is not None:
            configuration["status_refresh_seconds"] = status_refresh_seconds
        self._configuration = json.dumps(configuration, separators=(",", ":")).encode()
        _require(type(owner_helper) is bool and (not owner_helper or credential_source == "keychain"))
        self._owner_helper = owner_helper
        self._enabled, self._credential_source = enabled, credential_source
        self.serial_hash = hashlib.sha256(serial.encode()).hexdigest()

    @property
    def configuration(self):
        return json.loads(self._configuration)

    def _verify(self):
        try:
            p = self.executable
            _require(p.is_absolute() and p.resolve(strict=True) == p, "report_helper_unqualified")
            fd = os.open(p, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
            with os.fdopen(fd, "rb") as f:
                before = os.fstat(f.fileno())
                _require(stat.S_ISREG(before.st_mode) and before.st_uid in (0, os.geteuid()) and before.st_mode & 0o111
                         and not before.st_mode & 0o022 and before.st_size <= 64 << 20, "report_helper_unqualified")
                digest = hashlib.sha256()
                while data := f.read(65536):
                    digest.update(data)
                after, named = os.fstat(f.fileno()), p.stat()
                _require((before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
                         (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns)
                         and (named.st_dev, named.st_ino) == (after.st_dev, after.st_ino)
                         and digest.hexdigest() == self.expected_hash, "report_helper_unqualified")
        except (OSError, RuntimeError):
            raise ReportStreamError("report_helper_unqualified") from None

    def run_once(self, sink_factory, *, cancel, credential=None):
        _require(self._enabled, "report_subscriber_disabled")
        _require((credential is None and self._credential_source == "keychain") or
                 (type(credential) is bytes and 0 < len(credential) <= 128 and self._credential_source == "pipe"),
                 "report_credential_pipe_invalid")
        _require(not cancel.is_set(), "report_cancelled")
        self._verify()
        decoder = ReportFrameDecoder(self.serial_hash, sink_factory)
        process, selector, descriptors = None, None, []
        started = last_event = time.monotonic()
        try:
            config_r, config_w = os.pipe(); report_r, report_w = os.pipe()
            descriptors.extend((config_r, config_w, report_r, report_w))
            config = self._configuration
            _require(len(config) <= 4096)
            os.write(config_w, config); os.close(config_w); descriptors.remove(config_w)
            argv = [str(self.executable), "--report-config-fd" if self._owner_helper else "--config-fd", str(config_r), "--report-fd", str(report_w)]
            inherited = [config_r, report_w]
            if credential is not None:
                credential_r, credential_w = os.pipe(); descriptors.extend((credential_r, credential_w))
                os.write(credential_w, credential); os.close(credential_w); descriptors.remove(credential_w)
                argv.extend(("--credential-fd", str(credential_r))); inherited.append(credential_r)
            environment = {k: os.environ[k] for k in ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ and (k != "HOME" or os.environ[k])}
            environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
            process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                pass_fds=inherited, close_fds=True, start_new_session=True, env=environment)
            for fd in inherited:
                os.close(fd); descriptors.remove(fd)
            selector = selectors.DefaultSelector()
            os.set_blocking(report_r, False); os.set_blocking(process.stderr.fileno(), False)
            selector.register(report_r, selectors.EVENT_READ, "report")
            selector.register(process.stderr, selectors.EVENT_READ, "stderr")
            error_bytes, ended = 0, False
            while not ended:
                if cancel.is_set():
                    raise ReportStreamError("report_cancelled")
                now = time.monotonic()
                _require(now - (last_event if decoder.subscribed else started) < (45 if decoder.subscribed else 60), "report_subscriber_timeout")
                for key, _ in selector.select(.1):
                    fd = key.fd
                    try:
                        chunk = os.read(fd, 65536)
                    except BlockingIOError:
                        continue
                    if not chunk:
                        selector.unregister(key.fileobj)
                        if key.data == "report":
                            decoder.eof(); ended = True
                        continue
                    if key.data == "stderr":
                        error_bytes += len(chunk)
                        _require(error_bytes <= 16384, "report_helper_output_limit")
                    else:
                        previous = decoder._last
                        decoder.feed(chunk)
                        if decoder._last != previous:
                            last_event = time.monotonic()
                        if decoder._closed:
                            ended = True
                if process.poll() is not None and not selector.get_map():
                    decoder.eof(); ended = True
            return decoder.reason
        except ReportStreamError:
            raise
        except (OSError, ValueError):
            raise ReportStreamError("report_subscriber_io_failed") from None
        finally:
            decoder.close("report_subscriber_stopped")
            if selector is not None:
                selector.close()
            if process is not None:
                try:
                    if process.poll() is None:
                        os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    # macOS may retire the process group between poll and kill.
                    # If our child still exists, stop that owned child directly.
                    if process.poll() is None:
                        process.kill()
                process.wait(timeout=2)
                if process.stderr:
                    process.stderr.close()
            for fd in descriptors:
                os.close(fd)
