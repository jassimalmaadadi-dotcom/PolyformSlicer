"""Reviewed AMS drying domain and adapter for the existing controller job ledger.

This module performs no network or UI operations by itself. Trusted setup must
provide an independently qualified OfficialDryingIO implementation and serialize
it with other operations on that official application. In particular, an AX
button label or the desktop's local two-second timer is NOT a printer report.

Policy follows verification/ams-drying/AMSDrying.swift. The controller owns the
review and source catalog; an HTTP caller must never construct these objects.
The adapter uses ControllerService.mark_running as its durable no-replay gate,
not a second physical-action ledger. Its caller completes that same job with the
returned outcome. A lost reply after input always remains uncertain.
"""
from __future__ import annotations

from dataclasses import asdict, dataclass
from enum import Enum, IntEnum
import math
import re
import threading
import time
from typing import Any, Callable, Protocol
import unicodedata
import uuid


MAX_EVIDENCE_AGE = 30.0  # Conservative local policy, not a firmware guarantee.


class DryingError(Exception):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


class AMSKind(IntEnum):
    PRO = 3
    HT = 4

    @property
    def maximum_temperature(self):
        return 65 if self == AMSKind.PRO else 85

    @property
    def slot_count(self):
        return 4 if self == AMSKind.PRO else 1


class DryState(IntEnum):
    OFF = 0
    CHECKING = 1
    DRYING = 2
    COOLING = 3
    STOPPING = 4
    ERROR = 5
    HEATER_OUT_OF_CONTROL = 6
    FACTORY_TESTING = 7


class DrySubstate(IntEnum):
    OFF = 0
    HEATING = 1
    DEHUMIDIFYING = 2


class PrintUse(str, Enum):
    IDLE = "idle"
    SELECTED_UNIT_PRINTING = "selected_unit_printing"
    OTHER_UNIT_PRINTING = "other_unit_printing"


class Action(str, Enum):
    START = "start"
    STOP = "stop"


@dataclass(frozen=True)
class AMSUnit:
    kind: AMSKind
    unit_id: int  # Physical AMS ID, never a tray/nozzle/extruder index.


@dataclass(frozen=True)
class OfficialOrigin:
    bundle_id: str
    app_version: str
    process_id: int
    process_started_at: float
    window_id: int
    layout_id: str


@dataclass(frozen=True)
class DryingBinding:
    printer_id: str
    serial_sha256: str
    controller_session_id: str
    connection_id: str
    selection_generation: int
    unit_generation: int  # Increment on removal, replacement, or rebinding.
    unit: AMSUnit
    origin: OfficialOrigin


@dataclass(frozen=True)
class Observed:
    value: Any
    received_monotonic: float | None


@dataclass(frozen=True)
class DryingPreset:
    preset_id: str
    filament_type: str
    # Source order: Pro idle, HT idle, Pro printing, HT printing.
    temperatures_c: tuple[float, ...]
    hours: tuple[float, ...]
    fully_dryable_in: frozenset[AMSKind]
    softening_c: float
    cooling_c: float
    heat_distortion_c: float


@dataclass(frozen=True)
class Slot:
    slot_id: int
    inserted: bool | None  # Recognized feed presence, not all stored spools.
    preset: DryingPreset | None


@dataclass(frozen=True)
class ReportedSettings:
    filament_type: str
    temperature_c: int
    duration_hours: int


@dataclass(frozen=True)
class DryingSnapshot:
    revision: int
    catalog_generation: int
    connected: bool
    binding: Observed
    present: Observed
    remote_drying: Observed
    upgrading: Observed
    state: Observed
    substate: Observed
    cannot_dry_reasons: Observed
    print_use: Observed
    slots: Observed
    # Full immutable, upstream-compatible presets for the bound physical nozzle.
    # Unknown nozzle/catalog context must leave this missing, not assume head 0.
    eligible_presets: Observed
    reported_settings: Observed


@dataclass(frozen=True)
class StartRequest:
    preset_id: str
    temperature_c: int
    duration_hours: int
    rotate_spools: bool

    @classmethod
    def from_minutes(cls, preset_id, temperature_c, duration_minutes, rotate_spools):
        if type(duration_minutes) is not int or not 60 <= duration_minutes <= 1440 or duration_minutes % 60:
            raise DryingError("drying_duration_out_of_range")
        return cls(preset_id, temperature_c, duration_minutes // 60, rotate_spools)


@dataclass(frozen=True)
class DryingRecipe:
    preset: DryingPreset
    temperature_c: int
    duration_hours: int
    rotate_spools: bool


@dataclass(frozen=True)
class DryingReview:
    review_id: str
    generation: int
    reviewed_monotonic: float
    action: Action
    snapshot: DryingSnapshot
    recipe: DryingRecipe | None
    warnings: tuple[str, ...]


@dataclass(frozen=True)
class Confirmation:
    review_id: str
    review_generation: int
    explicitly_confirmed: bool
    all_physical_contents_reviewed: bool = False
    rotation_storage_reviewed: bool = False


@dataclass(frozen=True)
class DialogEvidence:
    """Fresh readback of our owned official dialog, including the final guide.

    The IO implementation must prove the dialog was opened for this physical AMS
    and request. Identically numbered Pro/HT display names are insufficient.
    For Start, fields refer to actual selected material/temperature/hour/rotation
    readback, never the requested values merely echoed by the adapter.
    """
    request_id: str
    review_id: str
    review_generation: int
    binding: DryingBinding
    catalog_generation: int
    dialog_id: str
    input_control_id: str
    observed_monotonic: float
    action: Action
    input_enabled: bool
    preset_id: str | None = None
    filament_type: str | None = None
    temperature_c: int | None = None
    duration_hours: int | None = None
    rotate_spools: bool | None = None


@dataclass(frozen=True)
class DryingDispatch:
    request_id: str
    review: DryingReview
    dialog: DialogEvidence
    input_monotonic: float
    report_revision: int


@dataclass(frozen=True)
class DryingOutcome:
    state: str  # Existing ledger vocabulary: failed / uncertain / succeeded.
    input_attempted: bool
    progress: str
    error: str | None
    dispatch: DryingDispatch | None = None
    observed_state: DryState | None = None
    observed_monotonic: float | None = None

    def service_result(self):
        """Only a qualifying report supplies successful worker evidence.

        This establishes a reported state, not causation or a cold enclosure.
        The caller persists this on the existing claimed job, never resubmits it.
        """
        if self.state != "succeeded" or self.dispatch is None:
            return None
        dispatch = self.dispatch
        return {"evidence": "printer_execution_observed", "details": {
            "schema_version": 1, "request_id": dispatch.request_id,
            "review_id": dispatch.review.review_id, "review_generation": dispatch.review.generation,
            "binding": asdict(dispatch.dialog.binding), "action": dispatch.review.action.value,
            "recipe": None if dispatch.review.recipe is None else {
                "preset_id": dispatch.review.recipe.preset.preset_id,
                "filament_type": dispatch.review.recipe.preset.filament_type,
                "temperature_c": dispatch.review.recipe.temperature_c,
                "duration_hours": dispatch.review.recipe.duration_hours,
                "rotate_spools": dispatch.review.recipe.rotate_spools},
            "input_attempted": True, "progress": self.progress,
            "reported_state": self.observed_state.name.lower(),
            "reported_monotonic": self.observed_monotonic,
            "causality_proven": False, "enclosure_cold_proven": False}}


class OfficialDryingIO(Protocol):
    """Required trusted worker seam, not a supplied production implementation.

    All methods must enforce the monotonic deadline and use bounded worker I/O.
    observe returns field-specific ACTUALLY RECEIVED reports, never local button
    state/countdowns or merged fields stamped with an unrelated snapshot time.
    prepare may open/change our dialog and advance Next, but MUST NOT Start/Stop.
    inspect revalidates ownership, selected printer/unit, final guide and input.
    invoke attempts exactly one reviewed input, with no retry/reconnect/replay.
    """
    def observe(self, *, deadline: float) -> DryingSnapshot: ...
    def prepare(self, review: DryingReview, request_id: str, *, deadline: float,
                cancelled: Callable[[], bool]) -> DialogEvidence: ...
    def inspect(self, dialog: DialogEvidence, *, deadline: float) -> DialogEvidence: ...
    def invoke(self, dispatch: DryingDispatch, *, deadline: float) -> None: ...


def _number(value):
    return type(value) in (int, float) and math.isfinite(value)


def _text(value):
    return isinstance(value, str) and 0 < len(value.encode("utf-8")) <= 256 and not any(unicodedata.category(c) == "Cc" for c in value)


def _uuid(value):
    try:
        return type(value) is str and str(uuid.UUID(value)) == value
    except (ValueError, TypeError, AttributeError):
        return False


def _counter(value):
    return type(value) is int and 0 <= value < 2**63


def _fresh(observation, now):
    if type(observation) is not Observed or observation.value is None or observation.received_monotonic is None:
        raise DryingError("drying_missing_evidence")
    then = observation.received_monotonic
    if not _number(now) or not _number(then) or not 0 <= then <= now:
        raise DryingError("drying_invalid_clock")
    if now - then > MAX_EVIDENCE_AGE:
        raise DryingError("drying_stale_evidence")
    return observation.value


def _binding(value):
    if type(value) is not DryingBinding:
        raise DryingError("drying_identity_unqualified")
    unit, origin = value.unit, value.origin
    valid = (type(unit) is AMSUnit and type(unit.kind) is AMSKind and type(unit.unit_id) is int and
             (0 <= unit.unit_id <= 3 if unit.kind == AMSKind.PRO else 128 <= unit.unit_id <= 152))
    if not valid:
        raise DryingError("drying_invalid_unit")
    if (not _text(value.printer_id) or not isinstance(value.serial_sha256, str) or
            re.fullmatch(r"[0-9a-f]{64}", value.serial_sha256) is None or
            not _uuid(value.controller_session_id) or not _uuid(value.connection_id) or
            not _counter(value.selection_generation) or not _counter(value.unit_generation) or
            type(origin) is not OfficialOrigin or not all(_text(x) for x in (origin.bundle_id, origin.app_version, origin.layout_id)) or
            type(origin.process_id) is not int or origin.process_id <= 0 or
            not _number(origin.process_started_at) or origin.process_started_at <= 0 or
            type(origin.window_id) is not int or origin.window_id <= 0):
        raise DryingError("drying_identity_unqualified")
    return value


def _preset(value):
    if (type(value) is not DryingPreset or not _text(value.preset_id) or not _text(value.filament_type) or
            type(value.temperatures_c) is not tuple or len(value.temperatures_c) != 4 or
            type(value.hours) is not tuple or len(value.hours) != 4 or
            type(value.fully_dryable_in) is not frozenset or any(type(k) is not AMSKind for k in value.fully_dryable_in) or
            not all(_number(x) and 0 < x <= 2**31 - 1 for x in
                    value.temperatures_c + value.hours + (value.softening_c, value.cooling_c, value.heat_distortion_c))):
        raise DryingError("drying_incomplete_preset")
    return value


def _common(snapshot, now):
    if (type(snapshot) is not DryingSnapshot or not _counter(snapshot.revision) or
            not _counter(snapshot.catalog_generation) or type(snapshot.connected) is not bool):
        raise DryingError("drying_invalid_snapshot")
    if not snapshot.connected:
        raise DryingError("drying_disconnected")
    binding = _binding(_fresh(snapshot.binding, now))
    if _fresh(snapshot.present, now) is not True or _fresh(snapshot.remote_drying, now) is not True:
        raise DryingError("drying_unsupported_capability")
    if _fresh(snapshot.upgrading, now) is not False:
        raise DryingError("drying_upgrading")
    state = _fresh(snapshot.state, now)
    if type(state) is not DryState:
        raise DryingError("drying_missing_evidence")
    return binding, state


def review_drying(action, snapshot, *, now, generation, request=None):
    """Build a new immutable controller-owned review from a qualified report."""
    binding, state = _common(snapshot, now)
    if type(action) is not Action or not _counter(generation):
        raise DryingError("drying_invalid_review")
    warnings, recipe = [], None
    if action == Action.STOP:
        if request is not None or state not in (DryState.CHECKING, DryState.DRYING, DryState.ERROR, DryState.HEATER_OUT_OF_CONTROL):
            raise DryingError("drying_invalid_stop_state")
        warnings.append("cooling_is_not_cold")
        if state in (DryState.ERROR, DryState.HEATER_OUT_OF_CONTROL):
            warnings.append("heater_fault_needs_attention")
    else:
        if state not in (DryState.OFF, DryState.COOLING):
            raise DryingError("drying_invalid_start_state")
        if type(_fresh(snapshot.substate, now)) is not DrySubstate:
            raise DryingError("drying_missing_evidence")
        # Desktop allows sole reason 6; this conservative policy requires none.
        if _fresh(snapshot.cannot_dry_reasons, now) != ():
            raise DryingError("drying_firmware_prevents_start")
        if type(request) is not StartRequest or type(request.rotate_spools) is not bool:
            raise DryingError("drying_invalid_recipe")
        if type(request.temperature_c) is not int or not 45 <= request.temperature_c <= binding.unit.kind.maximum_temperature:
            raise DryingError("drying_temperature_out_of_range")
        if type(request.duration_hours) is not int or not 1 <= request.duration_hours <= 24:
            raise DryingError("drying_duration_out_of_range")
        presets = _fresh(snapshot.eligible_presets, now)
        if type(presets) is not tuple or not 1 <= len(presets) <= 4096:
            raise DryingError("drying_incomplete_preset")
        for preset in presets:
            _preset(preset)
        if len({p.preset_id for p in presets}) != len(presets):
            raise DryingError("drying_incomplete_preset")
        preset = next((p for p in presets if p.preset_id == request.preset_id), None)
        if preset is None:
            raise DryingError("drying_preset_not_eligible")
        slots = _fresh(snapshot.slots, now)
        if (type(slots) is not tuple or len(slots) != binding.unit.kind.slot_count or
                any(type(s) is not Slot or type(s.slot_id) is not int or type(s.inserted) is not bool for s in slots) or
                {s.slot_id for s in slots} != set(range(binding.unit.kind.slot_count))):
            raise DryingError("drying_incomplete_slots")
        printing = _fresh(snapshot.print_use, now)
        if type(printing) is not PrintUse:
            raise DryingError("drying_missing_evidence")
        inserted = [s for s in slots if s.inserted]
        if printing == PrintUse.SELECTED_UNIT_PRINTING and not inserted:
            raise DryingError("drying_inconsistent_print_use")
        if inserted and request.temperature_c > preset.heat_distortion_c:
            raise DryingError("drying_material_heat_limit")
        for slot in inserted:
            if slot.preset is None:
                raise DryingError("drying_unknown_inserted_material")
            material = _preset(slot.preset)
            if request.temperature_c > material.heat_distortion_c:
                raise DryingError("drying_material_heat_limit")
            index = 2 if binding.unit.kind == AMSKind.PRO else 3
            if printing == PrintUse.SELECTED_UNIT_PRINTING and request.temperature_c > min(material.temperatures_c[index], material.softening_c, material.heat_distortion_c):
                raise DryingError("drying_printing_temperature_limit")
        recipe = DryingRecipe(preset, request.temperature_c, request.duration_hours, request.rotate_spools)
        if binding.unit.kind not in preset.fully_dryable_in:
            warnings.append("may_not_completely_dry")
        warnings.append("review_all_physical_contents")
        if request.rotate_spools:
            warnings.append("arrange_spools_for_rotation")
        if state == DryState.COOLING:
            warnings.append("cooling_is_not_cold")
    return DryingReview(str(uuid.uuid4()), generation, now, action, snapshot, recipe, tuple(warnings))


def _revalidate(review, confirmation, latest, now):
    if (type(review) is not DryingReview or not _uuid(review.review_id) or
            type(confirmation) is not Confirmation or confirmation.review_id != review.review_id or
            type(confirmation.review_generation) is not int or confirmation.review_generation != review.generation or
            confirmation.explicitly_confirmed is not True):
        raise DryingError("drying_not_confirmed")
    _fresh(Observed(True, review.reviewed_monotonic), now)
    _common(review.snapshot, now)
    _common(latest, now)
    common = ("binding", "present", "remote_drying", "upgrading", "state")
    if latest.revision < review.snapshot.revision or any(getattr(review.snapshot, k).value != getattr(latest, k).value for k in common):
        raise DryingError("drying_context_changed")
    request = None
    if review.action == Action.START:
        if type(review.recipe) is not DryingRecipe or confirmation.all_physical_contents_reviewed is not True:
            raise DryingError("drying_not_confirmed")
        if review.recipe.rotate_spools and confirmation.rotation_storage_reviewed is not True:
            raise DryingError("drying_rotation_not_reviewed")
        if (latest.catalog_generation != review.snapshot.catalog_generation or
                any(getattr(review.snapshot, k).value != getattr(latest, k).value for k in
                    ("substate", "cannot_dry_reasons", "print_use", "slots", "eligible_presets"))):
            raise DryingError("drying_context_changed")
        r = review.recipe
        request = StartRequest(r.preset.preset_id, r.temperature_c, r.duration_hours, r.rotate_spools)
    refreshed = review_drying(review.action, latest, now=now, generation=review.generation, request=request)
    if refreshed.recipe != review.recipe or refreshed.warnings != review.warnings:
        raise DryingError("drying_context_changed")


def _dialog(dialog, review, request_id, now, started, previous=None):
    if (type(dialog) is not DialogEvidence or dialog.request_id != request_id or
            dialog.review_id != review.review_id or type(dialog.review_generation) is not int or
            dialog.review_generation != review.generation or dialog.binding != review.snapshot.binding.value or
            dialog.action != review.action or type(dialog.action) is not Action or dialog.input_enabled is not True or
            not _text(dialog.dialog_id) or not _text(dialog.input_control_id) or
            not _number(dialog.observed_monotonic) or dialog.observed_monotonic < started or
            (previous is not None and (dialog.dialog_id != previous.dialog_id or dialog.input_control_id != previous.input_control_id or
                                      dialog.observed_monotonic < previous.observed_monotonic))):
        raise DryingError("drying_dialog_unqualified")
    _binding(dialog.binding)
    _fresh(Observed(True, dialog.observed_monotonic), now)
    actual = (dialog.preset_id, dialog.filament_type, dialog.temperature_c, dialog.duration_hours, dialog.rotate_spools)
    if review.action == Action.START:
        r = review.recipe
        expected = (r.preset.preset_id, r.preset.filament_type, r.temperature_c, r.duration_hours, r.rotate_spools)
        if (type(dialog.catalog_generation) is not int or dialog.catalog_generation != review.snapshot.catalog_generation or actual != expected or
                type(dialog.temperature_c) is not int or type(dialog.duration_hours) is not int or type(dialog.rotate_spools) is not bool):
            raise DryingError("drying_dialog_recipe_changed")
    elif actual != (None,) * 5:
        raise DryingError("drying_dialog_unqualified")


def _nonregressing(previous, latest):
    if type(latest) is not DryingSnapshot or latest.revision < previous.revision:
        raise DryingError("drying_report_reordered")
    for key in ("state", "reported_settings"):
        old, new = getattr(previous, key), getattr(latest, key)
        if type(old) is not Observed or type(new) is not Observed:
            raise DryingError("drying_missing_evidence")
        if new.value is None:
            continue
        if latest.revision == previous.revision and new != old:
            raise DryingError("drying_report_reordered")
        if (_number(old.received_monotonic) and _number(new.received_monotonic) and
                new.received_monotonic < old.received_monotonic):
            raise DryingError("drying_report_reordered")


def report_progress(dispatch, snapshot, *, now):
    """Return a report classification; no report is proof of input causality."""
    binding, state = _common(snapshot, now)
    if binding != dispatch.dialog.binding:
        raise DryingError("drying_context_changed")
    if snapshot.revision <= dispatch.report_revision:
        return "awaiting_new_report", None, None
    at = snapshot.state.received_monotonic
    if at <= dispatch.input_monotonic:
        return "awaiting_received_state", None, None
    names = {DryState.OFF: "off_reported", DryState.CHECKING: "checking_reported",
             DryState.COOLING: "cooling_reported", DryState.STOPPING: "stopping_reported",
             DryState.ERROR: "fault_reported", DryState.HEATER_OUT_OF_CONTROL: "fault_reported",
             DryState.FACTORY_TESTING: "factory_testing_reported"}
    if state != DryState.DRYING:
        return names[state], state, at
    progress = "drying_without_matching_settings"
    if dispatch.review.action == Action.START:
        recipe = dispatch.review.recipe
        try:
            settings = _fresh(snapshot.reported_settings, now)
            if (type(settings) is ReportedSettings and type(settings.temperature_c) is int and
                    type(settings.duration_hours) is int and snapshot.reported_settings.received_monotonic > dispatch.input_monotonic and
                    settings == ReportedSettings(recipe.preset.filament_type, recipe.temperature_c, recipe.duration_hours)):
                progress = "drying_with_matching_settings_reported"
        except DryingError:
            pass
    return progress, state, at


class DryingControlAdapter:
    """Executor to wire into WorkerSupervisor under its operation lock.

    execute_claim does not claim, complete, submit, or retry jobs. The caller must
    resolve the controller-owned review, then pass the existing service claim.
    `service.mark_running` is the sole durable pre-input transition and must not
    be replaced with an unconditional callback. No qualifying live IO is supplied
    here; constructing this adapter alone must not advertise a capability.
    """
    def __init__(self, io: OfficialDryingIO, *, monotonic=time.monotonic, sleep=time.sleep,
                 preparation_timeout=20.0, observation_timeout=10.0, poll_interval=0.25):
        if (not all(_number(v) for v in (preparation_timeout, observation_timeout, poll_interval)) or
                not 0 < preparation_timeout <= 30 or not 0 < observation_timeout <= 30 or not 0 < poll_interval <= 1):
            raise ValueError("bounded_drying_timeouts_required")
        self.io, self.clock, self.sleep = io, monotonic, sleep
        self.preparation_timeout, self.observation_timeout, self.poll_interval = preparation_timeout, observation_timeout, poll_interval
        self._lock = threading.Lock()

    @staticmethod
    def _job(service, job, review):
        binding = review.snapshot.binding.value
        if (not isinstance(job, dict) or not _uuid(job.get("id")) or
                service.session_id != binding.controller_session_id or job.get("printer_id") != binding.printer_id or
                job.get("kind") != "ams_dry_" + review.action.value):
            raise DryingError("drying_job_mismatch")
        expected = {"ams_id": str(binding.unit.unit_id)}
        if review.action == Action.START:
            expected.update(temperature_c=review.recipe.temperature_c, duration_minutes=review.recipe.duration_hours * 60)
        params = job.get("parameters")
        if not isinstance(params, dict) or params not in (expected, {**expected, "review_id": review.review_id}) or any(type(params[k]) is not type(v) for k, v in expected.items()):
            raise DryingError("drying_job_mismatch")
        current = service.get_job(job["id"])
        if (current.get("state") != "awaiting_execution" or
                any(current.get(k) != job.get(k) for k in ("id", "kind", "printer_id", "parameters"))):
            raise DryingError("drying_job_not_claimed")

    def execute_claim(self, service, job, claim_token, review, confirmation, *, cancel=None):
        cancelled = (lambda: False) if cancel is None else cancel.is_set
        if not self._lock.acquire(blocking=False):
            return DryingOutcome("failed", False, "not_started", "drying_adapter_busy")
        attempted, dispatch = False, None
        try:
            self._check(cancelled)
            _revalidate(review, confirmation, review.snapshot, self.clock())
            self._job(service, job, review)
            deadline = self.clock() + self.preparation_timeout
            latest = self.io.observe(deadline=deadline)
            self._check(cancelled, deadline)
            _revalidate(review, confirmation, latest, self.clock())
            _nonregressing(review.snapshot, latest)
            preparation_started = self.clock()
            dialog = self.io.prepare(review, job["id"], deadline=deadline, cancelled=cancelled)
            self._check(cancelled, deadline)
            _dialog(dialog, review, job["id"], self.clock(), preparation_started)
            previous = latest
            latest = self.io.observe(deadline=deadline)
            self._check(cancelled, deadline)
            _revalidate(review, confirmation, latest, self.clock())
            _nonregressing(previous, latest)
            inspected = self.io.inspect(dialog, deadline=deadline)
            self._check(cancelled, deadline)
            _dialog(inspected, review, job["id"], self.clock(), preparation_started, previous=dialog)
            _revalidate(review, confirmation, latest, self.clock())
            self._job(service, job, review)
            # Atomic durable transition rejects a duplicate even in a new adapter.
            # Keep ALL possible physical input strictly after this call returns.
            service.mark_running(job["id"], claim_token)
            self._check(cancelled, deadline)
            dispatch = DryingDispatch(job["id"], review, inspected, self.clock(), latest.revision)
            attempted = True
            self.io.invoke(dispatch, deadline=deadline)
            self._check(cancelled, deadline)
            return self._await_report(dispatch, cancelled)
        except DryingError as error:
            return DryingOutcome("uncertain" if attempted else "failed", attempted,
                                 "outcome_unknown" if attempted else "not_started", error.code, dispatch)
        except Exception:
            # No exception string, command output, or unqualified acknowledgment
            # becomes evidence. In particular, never replay an ambiguous input.
            return DryingOutcome("uncertain" if attempted else "failed", attempted,
                                 "outcome_unknown" if attempted else "not_started",
                                 "drying_outcome_unknown" if attempted else "drying_preparation_unavailable", dispatch)
        finally:
            self._lock.release()

    def _check(self, cancelled, deadline=None):
        if cancelled():
            raise DryingError("drying_cancelled")
        now = self.clock()
        if not _number(now) or now < 0:
            raise DryingError("drying_invalid_clock")
        if deadline is not None and now >= deadline:
            raise DryingError("drying_timeout")

    def _await_report(self, dispatch, cancelled):
        deadline = self.clock() + self.observation_timeout
        last = ("awaiting_new_report", None, None)
        previous = None
        # A second bound also terminates a faulty injected clock/sleep adapter.
        for _ in range(math.ceil(self.observation_timeout / self.poll_interval) + 1):
            self._check(cancelled, deadline)
            snapshot = self.io.observe(deadline=deadline)
            self._check(cancelled, deadline)
            last = report_progress(dispatch, snapshot, now=self.clock())
            if previous is not None:
                _nonregressing(previous, snapshot)
            previous = snapshot
            progress, state, at = last
            success = (progress == "drying_with_matching_settings_reported" if dispatch.review.action == Action.START
                       else progress in ("cooling_reported", "off_reported"))
            if success:
                return DryingOutcome("succeeded", True, progress, None, dispatch, state, at)
            if progress in ("fault_reported", "factory_testing_reported"):
                return DryingOutcome("uncertain", True, progress, "drying_fault_reported", dispatch, state, at)
            remaining = deadline - self.clock()
            if remaining <= 0:
                break
            self.sleep(min(self.poll_interval, remaining))
            if self.clock() >= deadline:
                break
        return DryingOutcome("uncertain", True, last[0], "drying_outcome_unknown", dispatch, last[1], last[2])
