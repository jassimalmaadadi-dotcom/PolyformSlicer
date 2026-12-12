"""Trusted report-stream composition for motion; importing never starts a source.

The supervisor supplies a pinned worker/qualification and installs sink_factory
only on an authenticated ReportFrameDecoder. Each subscription owns a NEW
MotionReportProvider. No HTTP body, UI label, GET time or simulated printer state
is a source of motion qualification. This module never invokes a worker action.
"""
from __future__ import annotations

from datetime import datetime, timezone
import math
import json
import re
import threading
import time
import unicodedata
import uuid

from .lan_print import RACK_MODELS
from .motion_control import (MAX_AGE, MotionControlAdapter, MotionError,
                             MotionQualificationBinding, MotionReportProvider, _unique)

ACTION_PARAMETERS = {"home": ("home", {"axes": ["x", "y", "z"]})}
ACTION_PARAMETERS.update({axis + sign + str(step): ("jog", {"axis": axis, "distance_mm": direction * step})
                         for axis in "xyz" for sign, direction in (("Minus", -1), ("Plus", 1)) for step in (1, 10)})
_STATUS_KEYS = frozenset({"schema_version", "printer_id", "serial_sha256", "adapter_session_id", "provider_id",
                          "selection_generation", "hardware_generation", "revision", "snapshot_id", "observed_at",
                          "home_flags", "idle", "upgrading"})


def _uuid(value):
    try:
        return type(value) is str and str(uuid.UUID(value)) == value
    except (ValueError, TypeError, AttributeError):
        return False


def _generation(value):
    # Canonical identity also traverses JSON/JavaScript Number in the relay.
    return type(value) is int and 0 <= value < 2**53


def _text(value):
    return (type(value) is str and 0 < len(value.encode("utf-8")) <= 128 and value == value.strip()
            and not any(unicodedata.category(c) in {"Cc", "Cf"} for c in value))


def _serial(value):
    return type(value) is str and re.fullmatch(r"[a-f0-9]{64}", value) is not None


class _MotionSink:
    """A stream-specific receiver; late retirement cannot close a newer stream."""
    def __init__(self, owner, provider):
        self._owner, self._provider, self._closed = owner, provider, False

    def receive(self, raw, receipt):
        with self._owner._lock:
            if self._closed or self._owner._provider is not self._provider:
                raise MotionError("motion_runtime_session_retired")
            try:
                result = self._provider.receive(raw, receipt)
                self._owner._observe_model(raw, receipt)
                return result
            except (ValueError, TypeError, OverflowError):
                self.disconnect()
                raise

    def disconnect(self):
        with self._owner._lock:
            if self._closed:
                return
            self._closed = True
            self._provider.disconnect()
            if self._owner._provider is self._provider:
                self._owner._provider = self._owner._adapter = None
                self._owner._model_evidence = None
                self._owner._full_status_uptime = None
                self._owner._full_status_seen = False


class MotionRuntime:
    """One configured target, zero or one active authenticated stream provider.

    status is a read-only DTO publisher. context_factory is the trusted service
    admission hook; get_adapter supplies the existing adapter to the supervisor.
    Dispatch remains under the existing supervisor operation lock and durable
    ControllerService claim gate, outside this runtime.
    """
    def __init__(self, *, printer_id, verified_serial_sha256, expected_printer_label,
                 selection_generation, hardware_generation, worker=None, qualification=None,
                 enabled=False, wall=time.time, monotonic=time.monotonic):
        if (not _text(printer_id) or not _serial(verified_serial_sha256) or not _text(expected_printer_label)
                or not _generation(selection_generation) or not _generation(hardware_generation)
                or type(enabled) is not bool or not callable(wall) or not callable(monotonic)
                or (qualification is not None and type(qualification) is not MotionQualificationBinding)
                or (worker is not None and (getattr(worker, "adapter", None) != "studio"
                                            or not callable(getattr(worker, "request", None))))
                or (enabled and (qualification is None or worker is None or getattr(worker, "motion_control", False) is not True))):
            raise ValueError("invalid_motion_runtime_configuration")
        self.printer_id, self.serial_sha256, self.label = printer_id, verified_serial_sha256, expected_printer_label
        self.selection_generation, self.hardware_generation = selection_generation, hardware_generation
        self.worker, self.qualification, self.enabled = worker, qualification, enabled
        self.wall, self.clock = wall, monotonic
        self._lock = threading.RLock()
        self._provider = self._adapter = None
        self._model_evidence = None
        self._full_status_uptime = None
        self._full_status_seen = False
        self._model_subscribed_at = None
        self._unqualified_serials = set()
        self.model_restrictions = None
        self._seen_sessions = set()
        self._closed = False

    def sink_factory(self, session_id, serial_sha256):
        """ReportFrameDecoder callback after its authenticated subscribed frame."""
        with self._lock:
            if self._closed:
                raise MotionError("motion_runtime_closed")
            if (not _uuid(session_id) or serial_sha256 != self.serial_sha256
                    or session_id in self._seen_sessions or len(self._seen_sessions) >= 4096):
                self.retire()
                raise MotionError("motion_runtime_binding_changed")
            self.retire()
            # Never restore provider state or reuse an old stream UUID on reconnect.
            provider = MotionReportProvider(printer_id=self.printer_id, verified_serial_sha256=self.serial_sha256,
                session_id=session_id, selection_generation=self.selection_generation,
                hardware_generation=self.hardware_generation, wall=self.wall, monotonic=self.clock)
            self._seen_sessions.add(session_id)
            adapter = None
            if self._configured():
                adapter = MotionControlAdapter(worker=self.worker, reports=provider, expected_printer_label=self.label,
                    qualification=self.qualification, enabled=True, wall=self.wall, monotonic=self.clock)
            self._provider, self._adapter = provider, adapter
            self._model_subscribed_at = datetime.fromtimestamp(self.wall(), timezone.utc).isoformat().replace("+00:00", "Z")
            return _MotionSink(self, provider)

    def _observe_model(self, raw, receipt):
        # Called only after the existing stream provider validates this frame,
        # receipt, sequence and current authenticated subscription.
        try:
            obj = json.loads(raw, object_pairs_hook=_unique,
                             parse_constant=lambda _: (_ for _ in ()).throw(ValueError("nonfinite")))
            report = obj.get("print", {})
            if (type(report) is dict and report.get("command") == "push_status" and
                type(report.get("msg", 0)) is int and report.get("msg", 0) in (0, 1) and
                "result" not in report and report.get("gcode_state") in ("IDLE", "FINISH", "FAILED", "RUNNING", "PAUSE", "PREPARE", "SLICING")):
                if report.get("msg", 0) == 0: self._full_status_seen = True
                if self._full_status_seen: self._full_status_uptime = receipt.received_uptime
            model = report.get("printer_type") if (type(report) is dict and report.get("command") == "push_status" and "result" not in report) else None
            info = obj.get("info", {})
            product = None
            if type(info) is dict and info.get("command") == "get_version" and type(info.get("module")) is list:
                ota = [m for m in info["module"] if type(m) is dict and m.get("name") == "ota"]
                if len(ota) == 1: product = ota[0].get("product_name")
            if model in RACK_MODELS or product in RACK_MODELS.values():
                self._unqualified_serials.add(receipt.serial_sha256)
                if self.model_restrictions is not None: self.model_restrictions.remember(receipt.serial_sha256)
            if not _text(model): model = None
            if not _text(product): product = None
            if model is None and product is None: return
            # A later contradictory report cannot erase a rack restriction.
            if self._model_evidence is not None and (self._model_evidence.get("printer_type") in RACK_MODELS or self._model_evidence.get("product_name") in RACK_MODELS.values()):
                return
            # A later version reply cannot refresh or override an already
            # observed, possibly unknown or unsupported printer_type.
            if model is None and self._model_evidence is not None and self._model_evidence.get("printer_type") is not None:
                return
            self._model_evidence = {
                "session_id": receipt.session_id, "printer_serial_sha256": receipt.serial_sha256,
                "printer_type": model, "product_name": product,
                "observed_at": datetime.fromtimestamp(receipt.received_at, timezone.utc).isoformat().replace("+00:00", "Z"),
                "_received_uptime": receipt.received_uptime,
            }
        except (ValueError, TypeError, OverflowError, OSError, AttributeError):
            self._model_evidence = None

    def model_status(self):
        """Current subscription and separately aged model evidence, never a cached grant."""
        with self._lock:
            if self._closed or self._provider is None: return None, None
            session = self._provider.session_id
            subscription = {"session_id": session, "printer_serial_sha256": self.serial_sha256, "subscribed_at": self._model_subscribed_at, "unqualified_observed": self.serial_sha256 in self._unqualified_serials or (self.model_restrictions is not None and self.model_restrictions.restricted(self.serial_sha256))}
            evidence = self._model_evidence
            if evidence is None: return subscription, None
            mono_age = self.clock() - evidence["_received_uptime"]
            if mono_age < 0: return subscription, None
            return subscription, {k: v for k, v in evidence.items() if k != "_received_uptime"}

    def model_report_is_current(self):
        # Identity prerequisites are independent of motion's additional fields.
        with self._lock:
            return (not self._closed and self._provider is not None and self._full_status_uptime is not None
                    and 0 <= self.clock() - self._full_status_uptime <= 30)

    def model_admission_status(self):
        with self._lock:
            subscription, evidence = self.model_status()
            return subscription, evidence, self.model_report_is_current()

    def model_report_age(self):
        """Seconds since this stream's last full status; None when it has no current one."""
        with self._lock:
            if not self.model_report_is_current(): return None
            return self.clock() - self._full_status_uptime

    def _configured(self):
        return (self.enabled and type(self.qualification) is MotionQualificationBinding
                and self.worker is not None and getattr(self.worker, "motion_control", False) is True)

    def retire(self):
        """Retire the current stream; a later connection must supply a new UUID."""
        with self._lock:
            if self._provider is not None:
                self._provider.disconnect()
            self._provider = self._adapter = None
            self._model_evidence = None
            self._full_status_uptime = None
            self._full_status_seen = False

    def set_generations(self, *, selection_generation, hardware_generation):
        """Trusted target/hardware invalidation. No status field can call this."""
        with self._lock:
            if self._closed:
                raise MotionError("motion_runtime_closed")
            if (not _generation(selection_generation) or not _generation(hardware_generation)
                    or selection_generation < self.selection_generation or hardware_generation < self.hardware_generation):
                self.retire()
                raise MotionError("motion_runtime_generation_invalid")
            if (selection_generation, hardware_generation) != (self.selection_generation, self.hardware_generation):
                self.retire()
                self.selection_generation, self.hardware_generation = selection_generation, hardware_generation

    def close(self):
        with self._lock:
            self.retire()
            self._closed = True

    def _status(self):
        if self._closed or self._provider is None:
            return None
        try:
            value = self._provider.status()
        except MotionError:
            return None
        # Protect the precise HTTP DTO boundary; no private provider fields are read.
        try:
            if (type(value) is not dict or set(value) != _STATUS_KEYS or type(value["schema_version"]) is not int
                    or value["schema_version"] != 1 or value["printer_id"] != self.printer_id
                    or value["serial_sha256"] != self.serial_sha256
                    or value["adapter_session_id"] != self._provider.session_id
                    or value["provider_id"] != self._provider.provider_id
                    or not all(_uuid(value[key]) for key in ("adapter_session_id", "provider_id", "snapshot_id"))
                    or value["selection_generation"] != self.selection_generation
                    or value["hardware_generation"] != self.hardware_generation
                    or not all(_generation(value[key]) for key in ("selection_generation", "hardware_generation", "revision"))
                    or (value["home_flags"] is not None and (type(value["home_flags"]) is not int or not 0 <= value["home_flags"] <= 7))
                    or type(value["idle"]) is not bool or type(value["upgrading"]) is not bool
                    or type(value["observed_at"]) is not str
                    or re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z", value["observed_at"]) is None):
                raise ValueError()
            observed = datetime.fromisoformat(value["observed_at"][:-1] + "+00:00").timestamp()
            now = self.wall()
            if type(now) not in (int, float) or not math.isfinite(now) or not 0 <= now - observed <= MAX_AGE:
                return None
        except (ValueError, TypeError, KeyError, OverflowError):
            self.retire()
            return None
        return dict(value)

    def status(self):
        """Exact status DTO or None. Never refreshes time, queries or invokes UI."""
        with self._lock:
            value = self._status()
            if value is None:
                return None
            actions = {key: False for key in ACTION_PARAMETERS}
            if self._configured() and self._adapter is not None:
                for key in self.qualification.targets:
                    kind, parameters = ACTION_PARAMETERS[key]
                    try:
                        self._provider.context(kind, parameters)
                    except MotionError:
                        continue
                    actions[key] = True
            return {**value, "actions": actions}

    def get_adapter(self):
        """Current existing adapter; a saved old adapter's provider is retired."""
        with self._lock:
            if not self._configured() or self._status() is None:
                return None
            return self._adapter

    def context(self, kind, values):
        """Trusted context hook, restricted to explicitly qualified controls."""
        with self._lock:
            adapter = self.get_adapter()
            if adapter is None:
                raise MotionError("motion_control_not_configured")
            if kind == "home" and values == {"axes": ["x", "y", "z"]}:
                key = "home"
            elif (kind == "jog" and type(values) is dict and set(values) == {"axis", "distance_mm"}
                  and values["axis"] in ("x", "y", "z") and type(values["distance_mm"]) in (int, float)
                  and values["distance_mm"] in (-10, -1, 1, 10)):
                key = values["axis"] + ("Minus" if values["distance_mm"] < 0 else "Plus") + str(abs(int(values["distance_mm"])))
            else:
                raise MotionError("motion_intent_invalid")
            if key not in self.qualification.targets:
                raise MotionError("motion_target_unqualified")
            return self._provider.context(kind, values)

    def context_factory(self, service, job):
        """Controller-owned admission binding for the existing durable job."""
        with self._lock:
            adapter = self.get_adapter()
            if adapter is None:
                raise MotionError("motion_control_not_configured")
            return adapter.bind_job(service, job)
