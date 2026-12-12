"""Trusted received-report -> existing Studio motion worker/ledger bridge.

Nothing is enabled, connected, qualified or installed by importing this module.
MotionReportProvider consumes original authenticated stream deliveries, using
the existing TaskStreamReceipt contract. HTTP callers cannot publish reports or
construct queued bindings. Worker requests/responses follow MotionControl.swift
and MotionQualification.swift exactly; no alternative physical-action protocol
or ledger is introduced. A fully verified UI request is terminal DELIVERED,
explicitly with physicalOutcome unobserved. Missing or partial delivery remains
UNCERTAIN and cannot be retried or bypassed by another intention.
"""
from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import math
import re
import threading
import time
import unicodedata
import uuid

from .service import ControllerError, parameters
from .task_observation import TaskStreamReceipt


MAX_AGE = 15.0
APPLICATION_VERSION = "02.08.02.61"
CONTEXT_KEYS = {"printerID", "sessionID", "snapshotID", "observedAt", "selectionGeneration",
                "hardwareGeneration", "homeFlag", "idle", "upgrading"}
MOTION_KEYS = {"schemaVersion", "requestID", "printerID", "context", "intent", "qualificationID",
               "identity", "beforeSnapshotID", "inputAttempts", "outcome", "physicalOutcome", "selectedSerialSHA256"}
IDENTITY_KEYS = {"processID", "processStartedAt", "windowID", "windowFrame", "applicationVersion"}
# MotionControlRunner returns typed errors only before attempts > 0. Afterwards
# every caught error is an uncertain MotionObservation. A duplicate worker claim
# is deliberately excluded: an earlier invocation may already have posted input.
PREINPUT_ERRORS = frozenset({
    "invalidRequest", "unsupportedCommand", "motionControlNotConfigured", "motionQualificationInvalid",
    "motionContextStale", "motionHomeStateUnverified", "motionSceneUnqualified", "motionHoverUnverified",
    "motionStorageFailure", "accessibilityPermissionRequired", "screenCapturePermissionRequired",
    "eventPostingPermissionRequired", "applicationNotRunning", "ambiguousApplication",
    "applicationSignatureInvalid", "accessibilityReadFailed", "targetNotVerified",
    "unsupportedApplicationVersion", "mainWindowListUnavailable", "unexpectedWindowCount",
    "mainWindowAttributeUnavailable", "modalWindowPresent", "windowGeometryUnavailable",
    "mainWindowCaptureNotUnique", "screenshotFailed", "recognitionFailed", "processStartUnavailable",
    "unverifiedAction", "ambiguousStagedInstance", "stagedInstanceChanged", "stageProcessStartUnavailable",
    "stageProcessExecutableMismatch", "stageProcessSignatureInvalid", "motionHomeDialogAlreadyOpen"})
# Specific, user-actionable job errors for selected pre-input rejections. All
# remain failed/not-sent; unlisted codes keep the generic motion_worker_rejected.
PREINPUT_JOB_ERRORS = {
    "motionHomeDialogAlreadyOpen": "motion_studio_home_dialog_open",
    "unexpectedWindowCount": "motion_studio_window_obstructed",
    "modalWindowPresent": "motion_studio_window_obstructed",
    "mainWindowCaptureNotUnique": "motion_studio_window_obstructed",
    "motionContextStale": "motion_context_stale",
    "accessibilityPermissionRequired": "motion_mac_permission_required",
    "screenCapturePermissionRequired": "motion_mac_permission_required",
    "eventPostingPermissionRequired": "motion_mac_permission_required",
    "applicationNotRunning": "motion_studio_not_running",
}
assert set(PREINPUT_JOB_ERRORS) <= PREINPUT_ERRORS


def sanitized_worker_outcome(response, bound, *, worker_sha256, received_at, received_uptime):
    """Closed diagnostic vocabulary; never retain raw stdout or arbitrary text.

    This records the correlated reply before classification, not proof that an
    actuator did or did not move. Only a typed failed reply with a reviewed
    pre-actuator error is classified as rejected before input by _result.
    """
    response = response if type(response) is dict else {}
    known_errors = PREINPUT_ERRORS | {"motionDuplicateRequest", "motionHomeDialogUnqualified",
        "inventoryTimedOut", "dialogNotRecognized", "dialogChangedDuringInspection", "unqualifiedWindowAspect"}
    raw_error = response.get("error")
    error = raw_error if type(raw_error) is str and raw_error in known_errors else (
        None if raw_error is None else "unrecognized_worker_error")
    payload = response.get("result")
    payload = payload if type(payload) is dict else {}
    allowed_payload = {"evidence", "motionControlConfigured", "motion", "mutationsEnabled"}
    motion = payload.get("motion")
    motion = motion if type(motion) is dict else {}
    known_motion = MOTION_KEYS | {"afterSnapshotID", "observedAt"}
    context_matches = False
    if type(motion.get("context")) is dict:
        try:
            context_matches = _canonical({"homeFlag": None, **motion["context"]}) == bound.context_json
        except (ValueError, TypeError, RecursionError):
            pass
    return {"schema_version": 1, "job_id": bound.job_id, "kind": bound.kind,
        "printer_id": bound.printer_id, "controller_session_id": bound.controller_session_id,
        "serial_sha256": bound.serial_sha256, "qualification_id": bound.qualification_id,
        "worker_sha256": worker_sha256 if type(worker_sha256) is str and re.fullmatch(r"[0-9a-f]{64}", worker_sha256) else None,
        "received_at": received_at, "received_uptime": received_uptime,
        "reply": {"version": 1 if type(response.get("version")) is int and response["version"] == 1 else None,
            "correlated": response.get("requestId") == bound.job_id,
            "ok": response.get("ok") if type(response.get("ok")) is bool else None,
            "state": response.get("state") if response.get("state") in ("succeeded", "failed", "uncertain") else None,
            "error": error, "result_present": response.get("result") is not None,
            "result_fields": sorted(set(payload) & allowed_payload),
            "unknown_result_fields": len(set(payload) - allowed_payload),
            "motion_fields": sorted(set(motion) & known_motion),
            "unknown_motion_fields": len(set(motion) - known_motion),
            "motion_outcome": motion.get("outcome") if motion.get("outcome") in ("requested", "unknown") else None,
            "input_attempts": motion.get("inputAttempts") if type(motion.get("inputAttempts")) is int and 0 <= motion["inputAttempts"] <= 2 else None,
            "context_matches": context_matches, "request_matches": motion.get("requestID") == bound.job_id,
            "qualification_matches": motion.get("qualificationID") == bound.qualification_id,
            "serial_matches": motion.get("selectedSerialSHA256") == bound.serial_sha256}}


class MotionError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def _number(value):
    return type(value) in (int, float) and math.isfinite(value)


def _uuid(value):
    try:
        return type(value) is str and str(uuid.UUID(value)) == value
    except (ValueError, TypeError, AttributeError):
        return False


def _text(value, maximum=128):
    return (type(value) is str and 0 < len(value.encode("utf-8")) <= maximum and value.strip() == value and
            not any(unicodedata.category(c) in {"Cc", "Cf"} for c in value))


def _generation(value):
    return type(value) is int and 0 <= value < 2**53


def _canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def _unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result: raise ValueError("duplicate_key")
        result[key] = value
    return result


def _moment(value):
    if type(value) is not str or re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z", value) is None:
        raise MotionError("motion_worker_result_invalid")
    try:
        return datetime.fromisoformat(value[:-1] + "+00:00").timestamp()
    except ValueError:
        raise MotionError("motion_worker_result_invalid") from None


def _whole_second(value):
    # Swift MotionContext uses ISO8601DateFormatter without fractionalSeconds.
    # Flooring the ORIGINAL receipt shortens its lease; never stamp request time.
    return datetime.fromtimestamp(value, timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


class MotionReportProvider:
    """One verified serial/session and selection/hardware generation.

    Attach only to the actual authenticated report receive callback. The receipt
    is the existing TaskStreamReceipt, captured once by that transport. Missing
    fields retain their ORIGINAL receipts, and unrelated packets cannot refresh
    them. A disconnect/identity/reordered receipt is terminal. Reconnection or a
    target/hardware change requires a new provider and invalidates queued jobs.

    Source mappings: DeviceManager.cpp is_in_printing_status; DevAxis home_flag
    low three bits; DevUpgrade::IsUpgrading / DevDefs.h display states 0..3.
    Unknown/missing upgrade dis_state is not inferred false from absence.
    """
    def __init__(self, *, printer_id, verified_serial_sha256, session_id,
                 selection_generation, hardware_generation, wall=time.time, monotonic=time.monotonic):
        if (not _text(printer_id) or type(verified_serial_sha256) is not str or
                re.fullmatch(r"[0-9a-f]{64}", verified_serial_sha256) is None or not _uuid(session_id) or
                not _generation(selection_generation) or not _generation(hardware_generation)):
            raise ValueError("invalid_motion_report_binding")
        self.printer_id, self.serial_sha256, self.session_id = printer_id, verified_serial_sha256, session_id
        self.selection_generation, self.hardware_generation = selection_generation, hardware_generation
        self.provider_id = str(uuid.uuid4())
        self.wall, self.clock = wall, monotonic
        self._lock = threading.RLock()
        self._fields = {}
        self._last = self._digest = self._snapshot = None
        self._revision = 0
        self._closed = False

    def disconnect(self):
        with self._lock:
            self._closed = True; self._fields.clear(); self._snapshot = None

    def _time(self, receipt):
        now, mono = self.wall(), self.clock()
        if (not all(_number(x) and x >= 0 for x in (now, mono, receipt.received_at, receipt.received_uptime)) or
                not 0 <= now - receipt.received_at < MAX_AGE or not 0 <= mono - receipt.received_uptime < MAX_AGE or
                abs((now - receipt.received_at) - (mono - receipt.received_uptime)) > 0.25):
            raise MotionError("motion_report_stale")

    def receive(self, payload, receipt):
        """Consume a bounded original report; no request/refresh is performed."""
        with self._lock:
            if self._closed: raise MotionError("motion_report_disconnected")
            try:
                if (type(receipt) is not TaskStreamReceipt or receipt.session_id != self.session_id or
                        receipt.serial_sha256 != self.serial_sha256 or type(receipt.sequence) is not int or receipt.sequence < 1):
                    raise MotionError("motion_report_binding_changed")
                self._time(receipt)
                if type(payload) is not bytes or not 0 < len(payload) <= 256 * 1024:
                    raise MotionError("motion_report_invalid")
                digest = hashlib.sha256(payload).digest()
                if self._last is not None:
                    if receipt.sequence == self._last.sequence:
                        if receipt != self._last or digest != self._digest:
                            raise MotionError("motion_report_replayed")
                        return False
                    if (receipt.sequence < self._last.sequence or receipt.received_at < self._last.received_at or
                            receipt.received_uptime < self._last.received_uptime):
                        raise MotionError("motion_report_reordered")
                raw = json.loads(payload, object_pairs_hook=_unique,
                                 parse_constant=lambda _: (_ for _ in ()).throw(ValueError("nonfinite")))
                if type(raw) is not dict or ("print" in raw and type(raw["print"]) is not dict):
                    raise MotionError("motion_report_invalid")
                report, updated = raw.get("print", {}), {}
                if report.get("command") != "push_status":
                    self._last, self._digest = receipt, digest
                    return False
                message_kind = report.get("msg", 0)
                if type(message_kind) is not int or message_kind not in (0, 1):
                    raise MotionError("motion_report_invalid")
                if "home_flag" in report:
                    home = report["home_flag"]
                    # Upstream DeviceManager reads int and DevAxis stores the
                    # same signed 32-bit field. Firmware may serialize either
                    # signed or unsigned representation; only bits 0/1/2 are
                    # X/Y/Z homing. Zero still grants no homed axis here.
                    if type(home) is not int or not -(2**31) <= home < 2**32: raise MotionError("motion_report_invalid")
                    updated["homeFlag"] = (home & 0xffffffff) & 7
                if "gcode_state" in report:
                    state = report["gcode_state"]
                    if type(state) is not str: raise MotionError("motion_report_invalid")
                    updated["idle"] = (True if state in {"IDLE", "FINISH", "FAILED"} else
                                       False if state in {"PAUSE", "RUNNING", "SLICING", "PREPARE"} else None)
                if "upgrade_state" in report:
                    upgrade = report["upgrade_state"]
                    if type(upgrade) is not dict: raise MotionError("motion_report_invalid")
                    if "dis_state" in upgrade:
                        state = upgrade["dis_state"]
                        if type(state) is not int: raise MotionError("motion_report_invalid")
                        updated["upgrading"] = state == 2 if state in (0, 1, 2, 3) else None
                    elif "status" in upgrade:
                        # DevUpgrade.cpp's explicit old-firmware fallback. An
                        # unknown status invalidates this field; it cannot leave
                        # an earlier false value admissible or guess false.
                        status = upgrade["status"]
                        if type(status) is not str: raise MotionError("motion_report_invalid")
                        active = {"DOWNLOADING", "FLASHING", "UPGRADE_REQUEST", "PRE_FLASH_START", "PRE_FLASH_SUCCESS"}
                        finished = {"UPGRADE_SUCCESS", "DOWNLOAD_FAIL", "FLASH_FAIL", "PRE_FLASH_FAIL", "UPGRADE_FAIL"}
                        updated["upgrading"] = True if status in active else False if status in finished else None
                self._last, self._digest = receipt, digest
                if updated:
                    self._fields.update({key: (value, receipt) for key, value in updated.items()})
                    self._snapshot = str(uuid.uuid4())
                    self._revision += 1
                return bool(updated)
            except (ValueError, TypeError, RecursionError, OverflowError) as error:
                self.disconnect()
                if isinstance(error, MotionError): raise
                raise MotionError("motion_report_invalid") from None

    def status(self):
        """Read original field receipts without renewing status or authority."""
        with self._lock:
            if self._closed: raise MotionError("motion_report_disconnected")
            values, receipts = {}, []
            for key in ("idle", "upgrading", "homeFlag"):
                field = self._fields.get(key)
                if field is None or field[0] is None:
                    if key == "homeFlag":
                        values[key] = None; continue
                    raise MotionError("motion_report_incomplete")
                try:
                    self._time(field[1])
                except MotionError:
                    if key == "homeFlag":
                        values[key] = None; continue
                    raise
                values[key] = field[0]; receipts.append(field[1])
            return {"schema_version": 1, "printer_id": self.printer_id,
                    "serial_sha256": self.serial_sha256, "adapter_session_id": self.session_id,
                    "provider_id": self.provider_id, "selection_generation": self.selection_generation,
                    "hardware_generation": self.hardware_generation, "revision": self._revision,
                    "snapshot_id": self._snapshot, "observed_at": _whole_second(min(r.received_at for r in receipts)),
                    "home_flags": values["homeFlag"], "idle": values["idle"], "upgrading": values["upgrading"]}

    def context(self, kind, values):
        """Exact MotionContext wire shape, with conservative oldest-field age."""
        with self._lock:
            if self._closed: raise MotionError("motion_report_disconnected")
            _intent(kind, values)
            required = ("idle", "upgrading", "homeFlag") if kind == "jog" else ("idle", "upgrading")
            actual, receipts = {}, []
            for key in required:
                field = self._fields.get(key)
                if field is None or field[0] is None: raise MotionError("motion_report_incomplete")
                self._time(field[1]); actual[key] = field[0]; receipts.append(field[1])
            if actual["idle"] is not True or actual["upgrading"] is not False:
                raise MotionError("motion_report_not_ready")
            if kind == "jog":
                bit = {"x": 1, "y": 2, "z": 4}[values["axis"]]
                if not actual["homeFlag"] & bit: raise MotionError("motion_home_unverified")
            else:
                actual["homeFlag"] = None
                optional = self._fields.get("homeFlag")
                if optional is not None and optional[0] is not None:
                    try:
                        self._time(optional[1]); actual["homeFlag"] = optional[0]; receipts.append(optional[1])
                    except MotionError:
                        pass  # Home is allowed with an unknown homing mask.
            observed = _whole_second(min(item.received_at for item in receipts))
            if not 0 <= self.wall() - _moment(observed) <= MAX_AGE:
                raise MotionError("motion_report_stale")
            return {"printerID": self.printer_id, "sessionID": self.session_id, "snapshotID": self._snapshot,
                    "observedAt": observed, "selectionGeneration": self.selection_generation,
                    "hardwareGeneration": self.hardware_generation, **actual}


def _intent(kind, values):
    if kind not in ("jog", "home"):
        raise MotionError("motion_request_invalid")
    try: parameters(kind, values)
    except (ControllerError, TypeError, KeyError): raise MotionError("motion_request_invalid") from None
    return ({"command": "home"} if kind == "home" else
            {"command": "jog", "axis": values["axis"], "distanceMM": int(values["distance_mm"])})


@dataclass(frozen=True)
class MotionQualificationBinding:
    """Trusted startup metadata from the actual approved worker qualification."""
    qualification_id: str
    application_version: str
    window_width: float
    window_height: float
    targets: frozenset[str]

    def __post_init__(self):
        allowed = {"home"} | {a + sign + str(n) for a in "xyz" for sign in ("Minus", "Plus") for n in (1, 10)}
        if (not _uuid(self.qualification_id) or self.application_version != APPLICATION_VERSION or
                not _number(self.window_width) or not 800 <= self.window_width <= 4096 or
                not _number(self.window_height) or not 600 <= self.window_height <= 4096 or
                type(self.targets) is not frozenset or not self.targets or not self.targets <= allowed):
            raise ValueError("invalid_motion_qualification_binding")


@dataclass(frozen=True)
class MotionQueuedBinding:
    """Controller-owned admission record; persist alongside the existing job."""
    job_id: str
    kind: str
    printer_id: str
    controller_session_id: str
    provider_id: str
    serial_sha256: str
    qualification_id: str
    parameters_json: bytes
    context_json: bytes
    admitted_at: float
    admitted_uptime: float


@dataclass(frozen=True)
class MotionOutcome:
    state: str
    input_possible: bool
    outcome: str
    error: str | None
    result: dict | None = None


def validate_service_result(result, job, state, *, expected_serial=None):
    """Validate motion evidence at ControllerService.complete's durable boundary.

    job is service._job(row). Freshness/qualification/source binding are checked
    by the adapter; this independently rejects cross-job receipts and all claims
    of physical success. Returns None on acceptance, raises MotionError otherwise.
    """
    try:
        if (type(result) is not dict or set(result) != {"evidence", "details"} or
                result["evidence"] != "motion_requested" or state not in ("delivered", "uncertain") or
                type(job) is not dict or job.get("kind") not in ("jog", "home")):
            raise MotionError("motion_worker_result_invalid")
        motion = result["details"]
        if (type(motion) is not dict or not MOTION_KEYS <= set(motion) or set(motion) - MOTION_KEYS - {"afterSnapshotID", "observedAt"} or
                type(motion["schemaVersion"]) is not int or motion["schemaVersion"] != 1 or
                motion["requestID"] != job.get("id") or not _uuid(motion["requestID"]) or
                motion["printerID"] != job.get("printer_id") or not _text(motion["printerID"]) or
                not _uuid(motion["qualificationID"]) or motion["physicalOutcome"] != "unobserved" or
                type(motion["selectedSerialSHA256"]) is not str or
                re.fullmatch(r"[0-9a-f]{64}", motion["selectedSerialSHA256"]) is None or
                (expected_serial is not None and motion["selectedSerialSHA256"] != expected_serial) or
                not _uuid(motion["beforeSnapshotID"]) or type(motion["inputAttempts"]) is not int or
                _canonical(motion["intent"]) != _canonical(_intent(job["kind"], job.get("parameters")))):
            raise MotionError("motion_worker_result_invalid")
        context = motion["context"]
        if type(context) is not dict: raise MotionError("motion_worker_result_invalid")
        context = {"homeFlag": None, **context}
        if (set(context) != CONTEXT_KEYS or context["printerID"] != motion["printerID"] or
                not _uuid(context["sessionID"]) or not _uuid(context["snapshotID"]) or
                not _generation(context["selectionGeneration"]) or not _generation(context["hardwareGeneration"]) or
                context["idle"] is not True or context["upgrading"] is not False or
                (context["homeFlag"] is not None and (type(context["homeFlag"]) is not int or not 0 <= context["homeFlag"] <= 7))):
            raise MotionError("motion_worker_result_invalid")
        _moment(context["observedAt"])
        if job["kind"] == "jog" and (context["homeFlag"] is None or not context["homeFlag"] & {"x": 1, "y": 2, "z": 4}[job["parameters"]["axis"]]):
            raise MotionError("motion_worker_result_invalid")
        identity = motion["identity"]
        if (type(identity) is not dict or set(identity) != IDENTITY_KEYS or
                type(identity["processID"]) is not int or not 0 < identity["processID"] < 2**31 or
                type(identity["windowID"]) is not int or not 0 < identity["windowID"] < 2**32 or
                not _number(identity["processStartedAt"]) or identity["processStartedAt"] <= 0 or
                identity["applicationVersion"] != APPLICATION_VERSION):
            raise MotionError("motion_worker_result_invalid")
        frame = identity["windowFrame"]
        if (type(frame) is not list or len(frame) != 2 or any(type(row) is not list or len(row) != 2 for row in frame) or
                any(not _number(v) or abs(v) > 1_000_000 for row in frame for v in row) or
                not 800 <= frame[1][0] <= 4096 or not 600 <= frame[1][1] <= 4096):
            raise MotionError("motion_worker_result_invalid")
        maximum = 2 if job["kind"] == "home" else 1
        if motion["outcome"] == "requested":
            if (state != "delivered" or motion["inputAttempts"] != maximum or not _uuid(motion.get("afterSnapshotID")) or
                    motion["beforeSnapshotID"] == motion["afterSnapshotID"]):
                raise MotionError("motion_worker_result_invalid")
            _moment(motion.get("observedAt"))
        elif motion["outcome"] == "unknown":
            if state != "uncertain" or not 1 <= motion["inputAttempts"] <= maximum or motion.get("afterSnapshotID") is not None or motion.get("observedAt") is not None:
                raise MotionError("motion_worker_result_invalid")
        else:
            raise MotionError("motion_worker_result_invalid")
        if len(_canonical(result)) > 16_384: raise MotionError("motion_worker_result_invalid")
    except (ValueError, TypeError, KeyError, OverflowError, RecursionError) as error:
        if isinstance(error, MotionError): raise
        raise MotionError("motion_worker_result_invalid") from None


class MotionControlAdapter:
    """Compose with WorkerProcess.request under the supervisor operation lock.

    Enabled defaults false. This adapter never changes worker argv, starts a
    report transport, advertises capability, submits or completes a job. Root
    persists bind_job's admission binding, then dispatches the same service claim.
    Existing service.mark_running is durable BEFORE the only worker invocation;
    the worker also has its independent durable MotionAttemptFileLedger.
    """
    def __init__(self, *, worker, reports, expected_printer_label, qualification,
                 enabled=False, wall=time.time, monotonic=time.monotonic):
        if (type(reports) is not MotionReportProvider or not _text(expected_printer_label) or
                type(qualification) is not MotionQualificationBinding or type(enabled) is not bool or
                getattr(worker, "adapter", None) != "studio" or not callable(getattr(worker, "request", None))):
            raise ValueError("invalid_motion_adapter_configuration")
        self.worker, self.reports, self.label, self.qualification = worker, reports, expected_printer_label, qualification
        self.enabled, self.wall, self.clock = enabled, wall, monotonic
        self._lock = threading.Lock()

    def bind_job(self, service, job):
        if not self.enabled: raise MotionError("motion_control_not_configured")
        self._worker_binding()
        if (type(job) is not dict or not _uuid(job.get("id")) or job.get("printer_id") != self.reports.printer_id):
            raise MotionError("motion_job_mismatch")
        intent = _intent(job.get("kind"), job.get("parameters"))
        key = "home" if intent["command"] == "home" else intent["axis"] + ("Minus" if intent["distanceMM"] < 0 else "Plus") + str(abs(intent["distanceMM"]))
        if key not in self.qualification.targets: raise MotionError("motion_target_unqualified")
        context = self.reports.context(job["kind"], job["parameters"])
        return MotionQueuedBinding(job["id"], job["kind"], job["printer_id"], service.session_id,
            self.reports.provider_id, self.reports.serial_sha256, self.qualification.qualification_id,
            _canonical(job["parameters"]), _canonical(context), self.wall(), self.clock())

    def _current(self, service, job, bound):
        if not self.enabled: raise MotionError("motion_control_not_configured")
        self._worker_binding()
        if (type(bound) is not MotionQueuedBinding or bound.controller_session_id != service.session_id or
                bound.provider_id != self.reports.provider_id or bound.serial_sha256 != self.reports.serial_sha256 or
                bound.qualification_id != self.qualification.qualification_id or
                type(job) is not dict or (job.get("id"), job.get("kind"), job.get("printer_id")) != (bound.job_id, bound.kind, bound.printer_id) or
                _canonical(job.get("parameters")) != bound.parameters_json):
            raise MotionError("motion_queued_binding_changed")
        current = service.get_job(bound.job_id)
        if (current.get("state") != "awaiting_execution" or
                any(_canonical(current.get(k)) != _canonical(job.get(k)) for k in ("id", "kind", "printer_id", "parameters"))):
            raise MotionError("motion_job_not_claimed")
        context = self.reports.context(bound.kind, job["parameters"])
        old = json.loads(bound.context_json)
        now, mono = self.wall(), self.clock()
        if (not all(_number(v) and v >= 0 for v in (now, mono, bound.admitted_at, bound.admitted_uptime)) or
                not 0 <= now - bound.admitted_at < MAX_AGE or not 0 <= mono - bound.admitted_uptime < MAX_AGE or
                abs((now - bound.admitted_at) - (mono - bound.admitted_uptime)) > .25 or
                not 0 <= bound.admitted_at - _moment(old.get("observedAt")) < MAX_AGE or
                bound.admitted_at - _moment(old["observedAt"]) + mono - bound.admitted_uptime >= MAX_AGE):
            raise MotionError("motion_review_expired")
        # Fresh actual reports may replace snapshot/time, never queued semantics.
        if set(old) != CONTEXT_KEYS or any(old[k] != context[k] for k in CONTEXT_KEYS - {"snapshotID", "observedAt"}):
            raise MotionError("motion_queued_binding_changed")
        return context

    def _worker_binding(self):
        serial = getattr(self.worker, "motion_printer_serial", None)
        if serial is not None and (type(serial) is not str or
                hashlib.sha256(serial.encode()).hexdigest() != self.reports.serial_sha256):
            raise MotionError("motion_worker_identity_invalid")

    @staticmethod
    def _cancel(cancel):
        if cancel is not None and cancel.is_set(): raise MotionError("motion_cancelled")

    def execute_claim(self, service, job, claim_token, bound, *, cancel=None):
        if not self._lock.acquire(blocking=False):
            return MotionOutcome("failed", False, "not_started", "motion_adapter_busy")
        dispatched = False
        try:
            self._cancel(cancel)
            self._current(service, job, bound)
            # The actual worker advertises this flag independently of generic
            # mutationsEnabled (which currently describes package preparation).
            cached_capabilities = getattr(self.worker, "motion_capabilities", None)
            if callable(cached_capabilities):
                # Production WorkerProcess is prewarmed before reports begin.
                # A cache miss fails; it never launches a slow query here.
                payload = cached_capabilities()
            else:
                # Existing injected/legacy worker seam retains its explicit
                # query. Production WorkerProcess always uses the pinned cache.
                cap_id = str(uuid.uuid4())
                capability = self.worker.request("capabilities", request_id=cap_id, cancel=cancel)
                if (not self._envelope(capability, cap_id) or capability["ok"] is not True or
                        capability["state"] != "succeeded" or type(capability.get("result")) is not dict):
                    raise MotionError("motion_worker_not_configured")
                payload = capability["result"]
            self._cancel(cancel)
            if (type(payload) is not dict or payload.get("motionControlConfigured") is not True or type(payload.get("supportedCommands")) is not list or
                    len(payload["supportedCommands"]) > 64 or any(type(c) is not str for c in payload["supportedCommands"]) or
                    bound.kind not in payload["supportedCommands"]):
                raise MotionError("motion_worker_not_configured")
            self._current(service, job, bound)
            fields = {"printerId": bound.printer_id, "expectedPrinterLabel": self.label,
                      "parameters": json.loads(bound.parameters_json), "motionContext": json.loads(bound.context_json)}
            self._cancel(cancel)
            service.mark_running(bound.job_id, claim_token)
            self._cancel(cancel)
            started = (self.wall(), self.clock())
            dispatched = True
            # Existing WorkerProcess owns executable verification, exact argv,
            # JSON request envelope, timeout, cancellation and response framing.
            response = self.worker.request(bound.kind, request_id=bound.job_id, fields=fields, cancel=cancel)
            service.record_motion_worker_outcome(bound.job_id, claim_token, response,
                worker_sha256=getattr(self.worker, "expected_sha", None))
            self._cancel(cancel)
            return self._result(response, bound, fields, started)
        except MotionError as error:
            return MotionOutcome("uncertain" if dispatched else "failed", dispatched,
                                 "unknown" if dispatched else "not_started", error.code)
        except Exception:
            return MotionOutcome("uncertain" if dispatched else "failed", dispatched,
                                 "unknown" if dispatched else "not_started",
                                 "motion_outcome_unknown" if dispatched else "motion_preparation_unavailable")
        finally:
            self._lock.release()

    @staticmethod
    def _envelope(response, request_id):
        return (type(response) is dict and not set(response) - {"version", "requestId", "ok", "state", "result", "error"} and
                type(response.get("version")) is int and response["version"] == 1 and response.get("requestId") == request_id and
                type(response.get("ok")) is bool and response.get("state") in ("succeeded", "failed", "uncertain"))

    def _result(self, response, bound, fields, started):
        if not self._envelope(response, bound.job_id): raise MotionError("motion_worker_result_invalid")
        if response["ok"] is False and response["state"] == "failed":
            if response.get("result") is not None: raise MotionError("motion_worker_result_invalid")
            code = response.get("error")
            if code in PREINPUT_ERRORS:
                return MotionOutcome("failed", False, "rejected_before_input",
                                     PREINPUT_JOB_ERRORS.get(code, "motion_worker_rejected"))
            if code == "motionDuplicateRequest":
                return MotionOutcome("uncertain", True, "unknown", "motion_duplicate_request")
            raise MotionError("motion_worker_result_invalid")
        if response.get("error") is not None: raise MotionError("motion_worker_result_invalid")
        payload = response.get("result")
        if (type(payload) is not dict or set(payload) != {"evidence", "motionControlConfigured", "motion", "mutationsEnabled"} or
                payload["evidence"] != "motion_requested" or payload["motionControlConfigured"] is not True or payload["mutationsEnabled"] is not False):
            raise MotionError("motion_worker_result_invalid")
        motion = payload["motion"]
        if (type(motion) is not dict or not MOTION_KEYS <= set(motion) or set(motion) - MOTION_KEYS - {"afterSnapshotID", "observedAt"} or
                type(motion["schemaVersion"]) is not int or motion["schemaVersion"] != 1 or motion["requestID"] != bound.job_id or
                motion["printerID"] != bound.printer_id or motion["qualificationID"] != bound.qualification_id or
                motion["selectedSerialSHA256"] != bound.serial_sha256 or
                motion["physicalOutcome"] != "unobserved" or type(motion["inputAttempts"]) is not int):
            raise MotionError("motion_worker_result_invalid")
        context = motion["context"]
        if type(context) is not dict: raise MotionError("motion_worker_result_invalid")
        # Synthesized Swift Codable omits a nil optional homeFlag in the echo.
        context = {"homeFlag": None, **context}
        if set(context) != CONTEXT_KEYS or _canonical(context) != _canonical(fields["motionContext"]):
            raise MotionError("motion_worker_context_changed")
        if _canonical(motion["intent"]) != _canonical(_intent(bound.kind, fields["parameters"])):
            raise MotionError("motion_worker_intent_changed")
        now = (self.wall(), self.clock())
        if (not all(_number(v) and v >= 0 for v in started + now) or now[0] < started[0] or now[1] < started[1] or
                abs((now[0] - started[0]) - (now[1] - started[1])) > 0.25):
            raise MotionError("motion_clock_changed")
        identity = motion["identity"]
        if (type(identity) is not dict or set(identity) != IDENTITY_KEYS or
                type(identity["processID"]) is not int or not 0 < identity["processID"] < 2**31 or
                type(identity["windowID"]) is not int or not 0 < identity["windowID"] < 2**32 or
                not _number(identity["processStartedAt"]) or not 0 < identity["processStartedAt"] <= started[0] or
                identity["applicationVersion"] != self.qualification.application_version):
            raise MotionError("motion_worker_identity_invalid")
        frame = identity["windowFrame"]
        if (type(frame) is not list or len(frame) != 2 or any(type(row) is not list or len(row) != 2 for row in frame) or
                any(not _number(v) or abs(v) > 1_000_000 for row in frame for v in row) or
                abs(frame[1][0] - self.qualification.window_width) > 1 or abs(frame[1][1] - self.qualification.window_height) > 1):
            raise MotionError("motion_worker_identity_invalid")
        if not _uuid(motion["beforeSnapshotID"]): raise MotionError("motion_worker_result_invalid")
        maximum = 2 if bound.kind == "home" else 1
        if motion["outcome"] == "requested":
            if (response["ok"] is not True or response["state"] != "succeeded" or motion["inputAttempts"] != maximum or
                    not _uuid(motion.get("afterSnapshotID")) or motion["beforeSnapshotID"] == motion["afterSnapshotID"]):
                raise MotionError("motion_worker_result_invalid")
            observed = _moment(motion.get("observedAt"))
            if not started[0] - 1 <= observed <= now[0] or now[0] - observed > MAX_AGE:
                raise MotionError("motion_worker_result_stale")
            error = None
        elif motion["outcome"] == "unknown":
            if (response["ok"] is not False or response["state"] != "uncertain" or
                    not 1 <= motion["inputAttempts"] <= maximum or motion.get("afterSnapshotID") is not None or motion.get("observedAt") is not None):
                raise MotionError("motion_worker_result_invalid")
            error = "motion_outcome_unknown"
        else:
            raise MotionError("motion_worker_result_invalid")
        # Return the validated actual MotionObservation, not a success claim or
        # a fabricated position report. Caller completes the existing job only.
        sanitized = json.loads(_canonical(motion))
        result = {"evidence": "motion_requested", "details": sanitized}
        state = "delivered" if motion["outcome"] == "requested" else "uncertain"
        validate_service_result(result, {"id": bound.job_id, "kind": bound.kind, "printer_id": bound.printer_id,
                                        "parameters": fields["parameters"]}, state, expected_serial=bound.serial_sha256)
        return MotionOutcome(state, True, motion["outcome"], None if state == "delivered" else error, result)
