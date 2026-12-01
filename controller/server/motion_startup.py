"""Optional authenticated reports and separately pinned Studio motion startup.

The existing subscriber owns executable verification, private pipes and its
child. This composition owns its thread and the explicit MotionRuntime. Neither
configured Cloud mode nor successful reports grant worker readiness.
"""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import threading
import uuid

from .motion_control import MotionError, MotionQualificationBinding
from .motion_runtime import MotionRuntime
from .report_stream import ERROR_CODES, MOTION_CONSUMER_CODES, MacReportSubscriber, ReportStreamError


# Reconnect only the read-only transport, never a worker action or queued job.
# A fresh UUID/provider is mandatory on every authenticated subscription.
REPORT_RETRY_BACKOFF = (1, 3, 10, 30)
REPORT_TRANSIENT_REASONS = frozenset({"report_disconnected", "report_stream_ended",
    "report_network_unavailable", "report_connection_timeout", "report_authentication_timeout",
    "report_subscription_timeout", "report_keepalive_timeout",
    "report_subscriber_timeout", "report_subscriber_io_failed", "report_motion_runtime_session_retired"})
REPORT_DIAGNOSTIC_REASONS = frozenset("report_" + code for code in ERROR_CODES | MOTION_CONSUMER_CODES) | frozenset({
    "report_disconnected", "report_stream_ended", "report_stream_truncated", "report_stream_closed",
    "report_stream_invalid", "report_stream_stale", "report_stream_order_changed", "report_stream_after_terminal",
    "report_stream_frame_limit", "report_stream_consumer_failed", "report_endpoint_invalid", "report_refresh_invalid",
    "report_helper_unqualified", "report_helper_output_limit", "report_subscriber_disabled",
    "report_credential_pipe_invalid", "report_subscriber_timeout", "report_subscriber_io_failed",
    "report_subscriber_stopped"})


class MotionStartupError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def motion_options(worker):
    motion = worker.get("motion")
    if "motion" not in worker:
        return None
    if type(motion) is not dict or type(motion.get("enabled")) is not bool:
        raise MotionStartupError("invalid_motion_configuration")
    if motion["enabled"] is False:
        if set(motion) != {"enabled"}:
            raise MotionStartupError("invalid_motion_configuration")
        return None
    keys = {"enabled", "application", "qualification_path", "qualification_sha256", "state_root"}
    if (set(motion) != keys or worker.get("adapter") != "connect" or
            type(worker.get("reports")) is not dict or worker["reports"].get("enabled") is not True or
            any(type(motion[k]) is not str or not Path(motion[k]).is_absolute()
                for k in ("application", "qualification_path", "state_root")) or
            type(motion["qualification_sha256"]) is not str or re.fullmatch(r"[a-f0-9]{64}", motion["qualification_sha256"]) is None):
        raise MotionStartupError("invalid_motion_configuration")
    return dict(motion)


def _qualification(options):
    """Metadata from exactly the private SHA-pinned worker qualification bytes."""
    from .service import parse_json
    try:
        path = Path(options["qualification_path"])
        if path.resolve(strict=True) != path:
            raise ValueError()
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
        with os.fdopen(fd, "rb") as source:
            before = os.fstat(source.fileno())
            if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or stat.S_IMODE(before.st_mode) != 0o600 or
                    before.st_nlink != 1 or not 1 <= before.st_size <= 65536):
                raise ValueError()
            raw = source.read(65537)
            after = os.fstat(source.fileno())
            if ((before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) !=
                    (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns) or
                    hashlib.sha256(raw).hexdigest() != options["qualification_sha256"]):
                raise ValueError()
        value = parse_json(raw)
        targets = value["targets"]
        if (type(value["schemaVersion"]) is not int or value["schemaVersion"] != 1 or value["approvedForInput"] is not True or
                type(value.get("serialNavigation")) is not dict or
                set(value["serialNavigation"]) != {"updateBounds", "updatePoint", "statusBounds", "statusPoint", "serialBounds"} or
                type(targets) is not list or not 1 <= len(targets) <= 13 or any(type(t) is not dict for t in targets) or
                len({t["key"] for t in targets}) != len(targets)):
            raise ValueError()
        return MotionQualificationBinding(str(uuid.UUID(value["qualificationID"])), value["applicationVersion"],
            value["windowWidth"], value["windowHeight"], frozenset(t["key"] for t in targets))
    except Exception:
        raise MotionStartupError("motion_qualification_unavailable") from None


def report_options(worker):
    """Validate local config without opening files, Keychain or a connection."""
    motion_options(worker)
    value = worker.get("reports")
    if "reports" not in worker:
        return None
    if type(value) is not dict or type(value.get("enabled")) is not bool:
        raise MotionStartupError("invalid_report_configuration")
    if value["enabled"] is False:
        if set(value) != {"enabled"}:
            raise MotionStartupError("invalid_report_configuration")
        return None
    keys = {"enabled", "executable", "executable_sha256", "host", "request_initial_status"}
    try:
        if (set(value) not in (keys, keys | {"status_refresh_seconds"}) or worker.get("adapter", "studio") != "connect" or
                type(worker.get("expectedPrinterSerial")) is not str or
                re.fullmatch(r"[A-Z0-9]{10,32}", worker["expectedPrinterSerial"]) is None or
                type(value["executable"]) is not str or not Path(value["executable"]).is_absolute() or
                type(value["executable_sha256"]) is not str or
                re.fullmatch(r"[a-f0-9]{64}", value["executable_sha256"]) is None or
                type(value["request_initial_status"]) is not bool or type(value["host"]) is not str):
            raise ValueError()
        if "status_refresh_seconds" in value and (value["request_initial_status"] is not True or
                type(value["status_refresh_seconds"]) is not int or not 3 <= value["status_refresh_seconds"] <= 300):
            raise ValueError()
        address = ipaddress.ip_address(value["host"])
        if (address.is_loopback or address.is_multicast or address.is_unspecified or
                not (address.is_private or address.is_link_local)):
            raise ValueError()
    except (ValueError, TypeError, KeyError):
        raise MotionStartupError("invalid_report_configuration") from None
    return dict(value)


class _CameraReportSink:
    """Fan out only reports already accepted by the existing motion sink.

    A false motion result can be a valid partial/unrelated report; it does not
    grant motion. Identity, receipt and JSON failures raise before camera sees
    anything. Both consumers retain the same original receipt and source epoch.
    """
    def __init__(self, motion, camera, session):
        self.motion, self.camera, self.session = motion, camera, session
        self.lock, self.closed = threading.RLock(), False

    def receive(self, raw, receipt):
        with self.lock:
            if self.closed:
                raise MotionError("motion_runtime_session_retired")
            try:
                result = self.motion.receive(raw, receipt)
                # MotionReportProvider has already bounded and strictly parsed
                # these exact bytes, including duplicate/nonfinite rejection.
                value = json.loads(raw)
                report = value.get("print") if type(value) is dict else None
                if type(report) is dict:
                    self.camera.receive(self.session, report, receipt)
                return result
            except Exception:
                self.disconnect()
                raise

    def disconnect(self):
        with self.lock:
            if self.closed:
                return
            self.closed = True
            try:
                self.motion.disconnect()
            finally:
                self.camera.disconnect(self.session)


class ReportOnlyMotionStartup:
    """Optional report subscription with bounded-rate recovery and owned cleanup."""
    def __init__(self, service, worker, stop, *, subscriber_factory=None,
                 runtime_factory=None, thread_factory=None, worker_factory=None, diagnostic=None,
                 camera_registry=None):
        self.stop = stop
        self.runtime = self.subscriber = self.thread = None
        self.camera_registry = self._camera_sink = None
        self._camera_lock = threading.RLock()
        self._started = self._thread_started = False
        self._thread_factory = thread_factory or threading.Thread
        self._diagnostic = diagnostic or (lambda value: None)
        options = report_options(worker)
        if options is None:
            return
        self.camera_registry = camera_registry
        if service.motion_controls is not None:
            raise MotionStartupError("report_runtime_already_configured")
        serial = worker["expectedPrinterSerial"]
        motion = motion_options(worker)
        qualification = motion_worker = None
        if motion is not None:
            from .supervisor import WorkerProcess
            qualification = _qualification(motion)
            motion_worker = (worker_factory or WorkerProcess)(worker["executable"], motion["application"],
                worker["executable_sha256"], adapter="studio", motion_control=True,
                motion_qualification_path=motion["qualification_path"], motion_state_root=motion["state_root"],
                motion_qualification_sha256=motion["qualification_sha256"], motion_printer_serial=serial)
        # Provider/session UUIDs fence each connection. Service worker selection
        # changes retire this source, rather than rebinding queued intentions.
        runtime = (runtime_factory or MotionRuntime)(printer_id=worker["printer_id"],
            verified_serial_sha256=hashlib.sha256(serial.encode()).hexdigest(),
            expected_printer_label=worker["printer_label"], selection_generation=0,
            hardware_generation=0, worker=motion_worker, qualification=qualification,
            enabled=motion is not None, wall=service.wall, monotonic=service.clock)
        runtime.model_restrictions = service.model_restrictions
        try:
            refresh_options = ({"status_refresh_seconds": options["status_refresh_seconds"]}
                               if "status_refresh_seconds" in options else {})
            subscriber = (subscriber_factory or MacReportSubscriber)(options["executable"],
                options["executable_sha256"], host=options["host"], serial=serial, enabled=True,
                request_initial_status=options["request_initial_status"], credential_source="keychain", **refresh_options)
        except BaseException:
            runtime.close()
            raise
        self.runtime, self.subscriber = runtime, subscriber
        service.motion_controls = runtime

    def _retire_camera(self):
        with self._camera_lock:
            sink, self._camera_sink = self._camera_sink, None
        if sink is not None:
            sink.disconnect()

    def _close_camera(self):
        try:
            self._retire_camera()
        finally:
            if self.camera_registry is not None:
                self.camera_registry.close()

    def _camera_sink_factory(self, session, serial_sha):
        self._retire_camera()
        with self._camera_lock:
            if self.stop.is_set():
                raise MotionError("motion_runtime_session_retired")
            motion = self.runtime.sink_factory(session, serial_sha)
            try:
                self.camera_registry.begin(session, serial_sha)
                if self.stop.is_set():
                    raise MotionError("motion_runtime_session_retired")
                sink = _CameraReportSink(motion, self.camera_registry, session)
                self._camera_sink = sink
                return sink
            except BaseException:
                try:
                    motion.disconnect()
                finally:
                    self.camera_registry.disconnect(session)
                raise

    def _emit(self, code, *, attempt, retry_after=None):
        # Fixed code only; never report exception text, target, path or stderr.
        try:
            self._diagnostic({"event": "controller_report_source", "code": code,
                "attempt": attempt, "retry_after_seconds": retry_after})
        except Exception:
            pass

    def _run(self):
        attempt = 0
        try:
            while not self.stop.is_set():
                attempt += 1
                try:
                    factory = self.runtime.sink_factory if self.camera_registry is None else self._camera_sink_factory
                    reason = self.subscriber.run_once(factory, cancel=self.stop)
                except ReportStreamError as error:
                    reason = error.code
                except Exception:
                    reason = None
                finally:
                    # Do not close the configured runtime until recovery ends;
                    # retire every old provider/adapter before waiting/retrying.
                    try:
                        self.runtime.retire()
                    finally:
                        self._retire_camera()
                code = ("report_cancelled" if self.stop.is_set() else reason
                    if type(reason) is str and reason in REPORT_DIAGNOSTIC_REASONS else "report_source_unavailable")
                retry_after = (REPORT_RETRY_BACKOFF[min(attempt - 1, len(REPORT_RETRY_BACKOFF) - 1)]
                    if not self.stop.is_set() and code in REPORT_TRANSIENT_REASONS else None)
                self._emit(code, attempt=attempt, retry_after=retry_after)
                if retry_after is None:
                    break
                if self.stop.wait(retry_after):
                    self._emit("report_cancelled", attempt=attempt)
                    break
        finally:
            try:
                self.runtime.close()
            finally:
                self._close_camera()

    def start(self):
        if self._started:
            raise MotionStartupError("report_source_already_started")
        self._started = True
        if self.runtime is None:
            return
        if self.stop.is_set():
            self.runtime.close()
            self._close_camera()
            raise MotionStartupError("report_source_cancelled")
        if self.runtime.enabled:
            try:
                if self.runtime.worker.prewarm_motion_capabilities(cancel=self.stop) is not True:
                    raise MotionStartupError("motion_capabilities_unavailable")
            except Exception:
                # Monitoring remains useful, but a failed/unconfigured static
                # query grants no motion. No lazy retry from a user command.
                self.runtime.enabled = False
                self._emit("motion_capabilities_unavailable", attempt=0)
        try:
            self.thread = self._thread_factory(target=self._run, name="studio-report-source", daemon=True)
            self.thread.start()
            self._thread_started = True
        except Exception:
            self.runtime.close()
            self._close_camera()
            raise MotionStartupError("report_source_start_failed") from None

    def is_alive(self):
        return self._thread_started and self.thread.is_alive()

    def shutdown(self, timeout=3):
        self.stop.set()
        if self.runtime is not None:
            self.runtime.close()
        self._close_camera()
        if self._thread_started:
            self.thread.join(timeout=timeout)
        return not self.is_alive()
