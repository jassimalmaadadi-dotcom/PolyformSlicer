"""Internal read-only stream -> TaskControls observation bridge; never activated here.

Trusted composition must verify the MQTT peer/serial and subscription first,
then give each transport generation a NEW adapter_session_id/TaskControls sink.
Only that stream's receive callback may supply bytes and its original receipt.
Receipt.sequence is a local receive counter, NOT a printer task/sequence ID.
This is not an HTTP decoder or a cryptographic attestation of caller dictionaries.
It neither connects, queries, installs service.task_controls nor invokes input.
"""
from dataclasses import dataclass
import hashlib
import json
import math
import unicodedata
import uuid

from . import print_review as review
from .service import ControllerError, utc
from .task_controls import TaskControls, observation

MAX_REPORT_BYTES = 256 * 1024
TASK_FIELDS = {"job_id", "task_id", "gcode_file", "gcode_state"}
REPORT_FIELDS = TASK_FIELDS | {"project_id", "profile_id", "subtask_id", "subtask_name"}
STATES = {"IDLE", "PREPARE", "RUNNING", "PAUSE", "FINISH", "FAILED"}


@dataclass(frozen=True)
class TaskStreamReceipt:
    """Metadata captured once at trusted transport receipt, never at reread."""
    session_id: str
    serial_sha256: str
    sequence: int
    received_at: float
    received_uptime: float


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate_key")
        result[key] = value
    return result


def _reject_constant(_):
    raise ValueError("nonfinite_json")


def _finite(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def _text(value, limit=256):
    review.text(value)
    if (value.strip() != value or len(value.encode("utf-8")) > limit or
            any(unicodedata.category(c) in {"Cc", "Cf"} for c in value)):
        raise review.ReviewInvalid()
    return value


def _job_id(value):
    # Python's JSON integer never passes through float, including Int64.max.
    if type(value) is int:
        number = value
    elif type(value) is str and 0 < len(value) <= 20 and value.isascii() and (
            value.isdecimal() or (value[0] in "+-" and value[1:].isdecimal())):
        number = int(value)
    else:
        raise review.ReviewInvalid()
    if not 0 < number < 2**63:
        raise review.ReviewInvalid()
    return str(number)


def _task_id(value):
    value = _text(value)
    if value.casefold() in {"unknown", "null", "none"}:
        raise review.ReviewInvalid()
    try:
        numeric = float(value)
    except ValueError:
        return value
    if not math.isfinite(numeric) or numeric <= 0:
        raise review.ReviewInvalid()
    if value.isascii() and (value.isdecimal() or (value[0] in "+-" and value[1:].isdecimal())):
        if str(int(value)) != value:
            raise review.ReviewInvalid()
    return value


class TaskObservationProvider:
    """One explicitly bound authenticated stream; disconnect is terminal.

    A new connection needs a new provider AND TaskControls adapter session.
    Reusing this provider cannot rearm an old accepted request after reconnect.
    The sink remains uninstalled unless trusted startup separately installs it.
    last_result contains fixed categories only; raw reports/errors are not logged.
    """
    def __init__(self, controls, *, session_id, verified_serial_sha256):
        if not isinstance(controls, TaskControls):
            raise ValueError("task_observation_sink_required")
        try:
            review.identifier(session_id)
            if (session_id != controls.adapter_session_id or
                    verified_serial_sha256 != controls.serial_sha256 or
                    type(verified_serial_sha256) is not str or len(verified_serial_sha256) != 64 or
                    any(c not in "0123456789abcdef" for c in verified_serial_sha256)):
                raise review.ReviewInvalid()
        except (review.ReviewInvalid, TypeError, ValueError):
            raise ValueError("task_observation_binding_invalid") from None
        self._controls = controls
        self._session = session_id
        self._serial = verified_serial_sha256
        self._closed = False
        self._last_receipt = None
        self._last_digest = None
        self._task = None
        self._task_receipt = None
        self.last_result = "waiting_for_complete_report"
        with controls.service.lock:
            # A second attachment must not restart receive counters on this sink.
            if getattr(controls, "_task_observation_binding_claimed", False):
                raise ValueError("task_observation_binding_already_used")
            controls._task_observation_binding_claimed = True
            # Explicit attachment retires its read model, never its ledger.
            controls.retire()

    def _retire(self, reason, *, close=False):
        self._controls.retire()
        self._task = self._task_receipt = None
        self._closed = self._closed or close
        self.last_result = reason
        return False

    def disconnect(self):
        with self._controls.service.lock:
            return self._retire("stream_disconnected", close=True)

    def expire(self):
        """Optional stream tick; sink reads independently enforce their TTL."""
        with self._controls.service.lock:
            if self._closed or self._task_receipt is None:
                return False
            try:
                self._validate_time(self._task_receipt)
            except (ValueError, OverflowError, OSError):
                return self._retire("receipt_expired_or_clock_changed")
            return True

    def _validate_time(self, receipt):
        now, mono = self._controls.service.wall(), self._controls.service.clock()
        if not all(_finite(x) for x in (now, mono, receipt.received_at, receipt.received_uptime)):
            raise ValueError("invalid_clock")
        if receipt.received_at > now or receipt.received_uptime > mono:
            raise ValueError("future_receipt")
        # utc() floors to the existing millisecond contract; never re-stamp now.
        observed_at = utc(receipt.received_at)
        wall_age = now - review.moment(observed_at)
        mono_age = mono - receipt.received_uptime
        # The wall-only sink must not get a longer TTL than the source receipt.
        # A rollback/incoherent clock therefore refuses, rather than extending it.
        if not (receipt.received_at <= now and 0 <= mono_age <= wall_age < 15):
            raise ValueError("stale_or_incoherent_receipt")
        return observed_at

    def receive(self, payload, receipt):
        """Consume one original MQTT delivery, under its verified stream binding."""
        with self._controls.service.lock:
            if self._closed:
                self.last_result = "stream_closed"
                return False
            if (type(receipt) is not TaskStreamReceipt or receipt.session_id != self._session or
                    receipt.serial_sha256 != self._serial):
                return self._retire("stream_binding_changed", close=True)
            if type(receipt.sequence) is not int or receipt.sequence < 1:
                return self._retire("invalid_receipt_sequence", close=True)
            try:
                if not all(_finite(x) for x in (receipt.received_at, receipt.received_uptime)):
                    raise ValueError("invalid_clock")
            except (ValueError, OverflowError):
                return self._retire("invalid_receipt_clock", close=True)
            if type(payload) is not bytes or not 0 < len(payload) <= MAX_REPORT_BYTES:
                return self._retire("invalid_report")
            digest = hashlib.sha256(payload).digest()
            old = self._last_receipt
            if old is not None:
                if receipt.sequence == old.sequence:
                    if receipt != old or digest != self._last_digest:
                        return self._retire("receipt_reused_with_changes", close=True)
                    self.expire()
                    self.last_result = "duplicate_receipt"
                    return False
                if (receipt.sequence < old.sequence or receipt.received_at < old.received_at or
                        receipt.received_uptime < old.received_uptime):
                    return self._retire("receipt_order_changed", close=True)
            self._last_receipt, self._last_digest = receipt, digest
            try:
                observed_at = self._validate_time(receipt)
            except (ValueError, OverflowError, OSError, TypeError):
                return self._retire("stale_or_incoherent_receipt")
            self.expire()
            try:
                root = json.loads(payload, object_pairs_hook=_unique_object, parse_constant=_reject_constant)
                if not isinstance(root, dict):
                    raise ValueError("invalid_envelope")
                report = root.get("print")
                if not isinstance(report, dict) or report.get("command") != "push_status":
                    self.last_result = "unrelated_message"
                    return False
                kind = report.get("msg", 0)
                if type(kind) is not int or kind not in (0, 1):
                    raise ValueError("unsupported_report")
                fields = REPORT_FIELDS.intersection(report)
                if not fields:
                    self.last_result = "unrelated_message"
                    return False
                values = {}
                for key in TASK_FIELDS.intersection(report):
                    value = (_job_id(report[key]) if key == "job_id" else
                             _task_id(report[key]) if key == "task_id" else _text(report[key]))
                    if key == "gcode_state" and value not in STATES:
                        raise review.ReviewInvalid()
                    values[key] = value
                if ("gcode_file" in values and "gcode_state" in values and
                        ("job_id" in values or "task_id" in values)):
                    candidate = observation({"schema_version": 1, "observation_id": str(uuid.uuid4()),
                        "printer_id": self._controls.printer_id, "serial_sha256": self._serial,
                        "adapter_session_id": self._session, "job_id": values.get("job_id"),
                        "task_id": values.get("task_id"), "filename": values["gcode_file"],
                        "state": values["gcode_state"], "observed_at": observed_at})
                    self._controls.publish(candidate)
                    self._task, self._task_receipt = values, receipt
                    self.last_result = "published"
                    return True
                if kind == 0 or (self._task is not None and any(
                        self._task.get(key) != value for key, value in values.items())):
                    return self._retire("incomplete_task_replacement")
                self.last_result = "partial_report_not_renewed"
                return False
            except (ControllerError, ValueError, TypeError, KeyError, UnicodeError, RecursionError, OverflowError):
                return self._retire("invalid_task_report")
