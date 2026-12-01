"""AMS slot metadata review/readback domain; no transport or production UI adapter.

Source: StatusPanel::on_filament_edit, AMSMaterialsSetting::on_select_ok,
MachineObject::command_ams_filament_settings and DevFilaSystemParser.
This deliberately excludes load/unload, RFID writes, calibration, spool-library
binding, external spools and multi-colour editing. The official Confirm also
saves a PA selection: an eventual qualified UI adapter MUST preserve it and
avoid Filament Manager binding. Selecting a compatible preset remains subject
to the official material checks; syntactic validation here is not compatibility.

Only a trusted authenticated receive callback may supply reports/receipts and
the independently verified printer/AMS binding. Never use HTTP assertions,
desktop optimistic caches, command echoes or reread times. Unit serial binding
comes from verified module/version inventory, not tray metadata. Zero/empty RFID
means UNKNOWN spool identity, not proof that the same physical spool remains.
"""
from __future__ import annotations

from dataclasses import dataclass
import json
import math
import re
import threading
import time
import uuid

from .task_observation import TaskStreamReceipt

MAX_AGE = 15.0  # Conservative local review policy, not a firmware guarantee.
MAX_REPORT_BYTES = 256 * 1024
METADATA_FIELDS = ("tray_info_idx", "setting_id", "tray_type", "tray_color",
                   "nozzle_temp_min", "nozzle_temp_max")
REQUIRED = ("ams_type", "present", "tag_uid") + METADATA_FIELDS
OPTIONAL = ("tray_uuid", "cols", "ctype")


class FilamentError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def _require(condition, code="filament_invalid"):
    if not condition:
        raise FilamentError(code)


def _text(value, *, empty=False, limit=128):
    _require(type(value) is str and (empty or bool(value)) and len(value) <= limit
             and value == value.strip() and all(32 <= ord(c) < 127 for c in value))
    return value


def _identifier(value):
    _require(type(value) is str)
    try:
        _require(str(uuid.UUID(value)) == value)
    except (ValueError, AttributeError):
        raise FilamentError("filament_invalid") from None


def _number(value, maximum):
    _require(type(value) is int and 0 <= value <= maximum)
    return value


def _hex(value, length=None):
    _require(type(value) is str and bool(re.fullmatch(r"[0-9a-fA-F]+", value))
             and (len(value) == length if length else len(value) <= 16))
    return value.upper()


@dataclass(frozen=True)
class SlotBinding:
    printer_id: str
    printer_serial_sha256: str
    session_id: str
    ams_id: int
    ams_type: int
    ams_serial_sha256: str
    slot_id: int
    selection_generation: int
    unit_generation: int

    def __post_init__(self):
        _text(self.printer_id)
        _identifier(self.session_id)
        for digest in (self.printer_serial_sha256, self.ams_serial_sha256):
            _require(type(digest) is str and bool(re.fullmatch(r"[0-9a-f]{64}", digest)))
        _number(self.ams_type, 4)
        _number(self.ams_id, 152)
        _number(self.slot_id, 3)
        _require((self.ams_type in (1, 2, 3) and self.ams_id <= 3)
                 or (self.ams_type == 4 and 128 <= self.ams_id <= 152 and self.slot_id == 0))
        _number(self.selection_generation, 2**63 - 1)
        _number(self.unit_generation, 2**63 - 1)

    @property
    def presence_bit(self):
        return self.ams_id * 4 + self.slot_id if self.ams_type < 4 else 16 + self.ams_id - 128


@dataclass(frozen=True)
class Metadata:
    # Wire names retained: tray_info_idx is the filament family ID; setting_id
    # is its exact preset setting ID. Neither is a spool identity.
    tray_info_idx: str
    setting_id: str
    tray_type: str
    tray_color: str
    nozzle_temp_min: int
    nozzle_temp_max: int

    def __post_init__(self):
        for name in METADATA_FIELDS[:3]:
            _text(getattr(self, name), empty=True)
        _require(self.tray_color == _hex(self.tray_color, 8))
        _number(self.nozzle_temp_min, 500)
        _number(self.nozzle_temp_max, 500)
        _require(self.nozzle_temp_min <= self.nozzle_temp_max)


@dataclass(frozen=True)
class Field:
    name: str
    value: str | int | bool | tuple[str, ...]
    receipt: TaskStreamReceipt


@dataclass(frozen=True)
class SlotSnapshot:
    binding: SlotBinding
    revision: int
    fields: tuple[Field, ...]
    last_receipt: TaskStreamReceipt

    def field(self, name):
        return next((f for f in self.fields if f.name == name), None)

    @property
    def metadata(self):
        _require(all(self.field(n) is not None for n in METADATA_FIELDS), "filament_report_incomplete")
        return Metadata(**{n: self.field(n).value for n in METADATA_FIELDS})


def _unique(pairs):
    result = {}
    for key, value in pairs:
        _require(key not in result, "filament_report_invalid")
        result[key] = value
    return result


def _field_value(name, value):
    if name in METADATA_FIELDS[:3] or name in ("tag_uid", "tray_uuid"):
        return _text(value, empty=True)
    if name == "tray_color":
        return _hex(value, 8)
    if name in ("nozzle_temp_min", "nozzle_temp_max"):
        if type(value) is str and re.fullmatch(r"[0-9]{1,3}", value):
            value = int(value)
        return _number(value, 500)
    if name == "cols":
        _require(type(value) is list and len(value) <= 8)
        return tuple(_hex(c, 8) for c in value)
    return _number(value, 2)  # ctype: multi=0, gradient=1, single=2.


class SlotReports:
    """One bound slot/stream. Disconnect, replacement or malformed input closes it.

    Missing fields retain their ORIGINAL receipts. No reception or snapshot
    operation refreshes fields not present in that received packet.
    """
    def __init__(self, binding, *, monotonic=time.monotonic, wall=time.time):
        _require(isinstance(binding, SlotBinding))
        self.binding, self.clock, self.wall = binding, monotonic, wall
        self._fields, self._last, self._revision, self._closed = {}, None, 0, False
        self._lock = threading.RLock()

    def close(self):
        with self._lock:
            self._closed = True
            self._fields.clear()

    def snapshot(self):
        with self._lock:
            _require(not self._closed and self._last is not None, "filament_source_unavailable")
            return SlotSnapshot(self.binding, self._revision, tuple(self._fields[n] for n in sorted(self._fields)), self._last)

    def receive(self, raw, receipt, binding):
        with self._lock:
            return self._receive(raw, receipt, binding)

    def _receive(self, raw, receipt, binding):
        _require(not self._closed, "filament_source_unavailable")
        try:
            _require(binding == self.binding and isinstance(receipt, TaskStreamReceipt)
                     and receipt.session_id == binding.session_id
                     and receipt.serial_sha256 == binding.printer_serial_sha256, "filament_source_changed")
            _number(receipt.sequence, 2**63 - 1)
            _require(receipt.sequence > 0)
            for stamp in (receipt.received_at, receipt.received_uptime):
                _require(type(stamp) in (int, float) and math.isfinite(stamp) and stamp >= 0)
            age = self.clock() - receipt.received_uptime
            _require(0 <= age <= MAX_AGE and abs((self.wall() - receipt.received_at) - age) <= .25,
                     "filament_receipt_invalid")
            if self._last:
                _require(receipt.sequence > self._last.sequence
                         and receipt.received_uptime >= self._last.received_uptime
                         and receipt.received_at >= self._last.received_at, "filament_receipt_reordered")
            _require(type(raw) is bytes and 0 < len(raw) <= MAX_REPORT_BYTES)
            packet = json.loads(raw, object_pairs_hook=_unique,
                                parse_constant=lambda _: (_ for _ in ()).throw(FilamentError("filament_report_invalid")))
            _require(type(packet) is dict and type(packet.get("print")) is dict)
            report = packet["print"]
            # Command echoes/optimistic UI caches are never readback evidence.
            if report.get("command") != "push_status":
                return False
            # DeviceManager accepts absent (LAN full), 0 (full), or 1 (diff).
            # Decode original bytes only: reconstructed base values do not gain
            # this packet's receipt. Python bool is deliberately not an int here.
            if "msg" in report:
                _require(type(report["msg"]) is int and report["msg"] in (0, 1))
            updates = {}
            if "ams" in report:
                ams = report["ams"]
                _require(type(ams) is dict)
                if "tray_exist_bits" in ams:
                    updates["present"] = bool(int(_hex(ams["tray_exist_bits"]), 16) & (1 << binding.presence_bit))
                if "ams" in ams:
                    # json_diff::restore_objects recurses only into objects:
                    # an included array replaces the entire previous array.
                    # Missing array KEY retains old field receipts; a present
                    # array lacking our bound MEMBER invalidates this source.
                    units = ams["ams"]
                    _require(type(units) is list and len(units) <= 32)
                    ids = [u.get("id") for u in units if type(u) is dict]
                    _require(len(ids) == len(units) and all(type(i) is str for i in ids)
                             and len(set(ids)) == len(ids))
                    _require(str(binding.ams_id) in ids, "filament_source_changed")
                    unit = units[ids.index(str(binding.ams_id))]
                    if "info" in unit:
                        kind = int(_hex(unit["info"]), 16) & 15
                        _require(kind == binding.ams_type, "filament_source_changed")
                        updates["ams_type"] = kind
                    if "tray" in unit:
                        trays = unit["tray"]
                        _require(type(trays) is list and len(trays) <= 4)
                        ids = [t.get("id") for t in trays if type(t) is dict]
                        _require(len(ids) == len(trays) and all(type(i) is str for i in ids)
                                 and len(set(ids)) == len(ids))
                        _require(str(binding.slot_id) in ids, "filament_source_changed")
                        tray = trays[ids.index(str(binding.slot_id))]
                        for name in ("tag_uid",) + METADATA_FIELDS + OPTIONAL:
                            if name in tray:
                                updates[name] = _field_value(name, tray[name])
            if any(n not in self._fields or self._fields[n].value != v for n, v in updates.items()):
                self._revision += 1
            self._fields.update({n: Field(n, v, receipt) for n, v in updates.items()})
            self._last = receipt
            return True
        except (ValueError, TypeError, KeyError, OverflowError, RecursionError):
            self.close()
            raise FilamentError("filament_report_rejected") from None


def _usable(snapshot, now):
    _require(isinstance(snapshot, SlotSnapshot), "filament_report_incomplete")
    _require(all(snapshot.field(n) is not None for n in REQUIRED), "filament_report_incomplete")
    _require(all(0 <= now - f.receipt.received_uptime <= MAX_AGE for f in snapshot.fields), "filament_report_stale")
    _require(snapshot.field("present").value is True, "filament_slot_empty")
    # This matches upstream IsBBL_Filament, not an RFID authenticity check.
    _require(not any(c != "0" for c in snapshot.field("tag_uid").value), "filament_rfid_read_only")
    ctype, cols = snapshot.field("ctype"), snapshot.field("cols")
    _require((ctype is None or ctype.value == 2) and (cols is None or len(cols.value) <= 1),
             "filament_multicolor_unsupported")
    return snapshot.metadata


@dataclass(frozen=True)
class EditReview:
    job_id: str
    before: SlotSnapshot
    desired: Metadata
    spool_identity: str = "unknown"


def review_edit(job_id, before, desired, *, now):
    _identifier(job_id)
    original = _usable(before, now)
    _require(isinstance(desired, Metadata) and desired.tray_info_idx and desired.tray_type
             and desired.nozzle_temp_max > 0, "filament_desired_invalid")
    _require(original != desired, "filament_unchanged")
    return EditReview(job_id, before, desired)


class EditAttempt:
    """One input opportunity, backed by the caller's existing durable ledger.

    claim_input(review) MUST atomically validate the bound queued job and claim
    its existing durable no-replay gate. False/exception means zero UI input.
    input_once(review) is a separately qualified official UI adapter, not supplied
    here. A return value/visible UI update never proves printer confirmation.
    This object is not a replacement ledger or a production adapter.
    Get current from the live provider immediately before submit/reconcile;
    retained snapshots are immutable records, not a connection liveness signal.
    """
    def __init__(self, review, *, monotonic=time.monotonic):
        _require(isinstance(review, EditReview))
        self.review, self.clock, self.state = review, monotonic, "reviewed"
        self._input_at, self._sequence = None, None
        self._source_lost = False
        self._lock = threading.Lock()

    def submit(self, current, *, claim_input, input_once, cancelled=lambda: False):
        with self._lock:
            _require(self.state == "reviewed", "filament_no_replay")
            self.state = "preparing"
            try:
                now = self.clock()
                _usable(self.review.before, now)  # Later reports cannot renew this review.
                _require(current.binding == self.review.before.binding
                         and current.revision == self.review.before.revision
                         and _usable(current, now) == self.review.before.metadata,
                         "filament_review_changed")
                if cancelled():
                    self.state = "cancelled_before_input"
                    return self.state
                _require(claim_input(self.review) is True, "filament_claim_rejected")
                now = self.clock()
                _usable(self.review.before, now)
                _usable(current, now)  # Claim latency cannot renew either evidence set.
                if cancelled():
                    self.state = "cancelled_before_input"
                    return self.state
                # The adapter must revalidate selected UI identity immediately
                # before its one Confirm input. A failure is conservatively unknown.
                self._input_at, self._sequence = self.clock(), current.last_receipt.sequence
                self.state = "unknown_after_input"
                input_once(self.review)
                self.state = "awaiting_report"
            except Exception:
                if self._input_at is None:
                    self.state = "rejected_before_input"
                # No automatic input retry, including on timeout/cancellation.
            return self.state

    def reconcile(self, current):
        with self._lock:
            _require(self._input_at is not None, "filament_input_not_attempted")
            if self.state == "metadata_reported":
                return self.state
            if self._source_lost:
                return "unknown_after_input"
            try:
                if current.binding != self.review.before.binding:
                    self._source_lost = True
                for name in ("tag_uid", "tray_uuid"):
                    original = self.review.before.field(name)
                    if original is not None and (current.field(name) is None
                                                or original.value != current.field(name).value):
                        self._source_lost = True
                if current.field("present") is not None and current.field("present").value is not True:
                    self._source_lost = True
                _require(not self._source_lost, "filament_source_changed")
                _require(_usable(current, self.clock()) == self.review.desired, "filament_value_unconfirmed")
                for name in REQUIRED:
                    field = current.field(name)
                    _require(field.receipt.sequence > self._sequence
                             and field.receipt.received_uptime > self._input_at, "filament_value_unconfirmed")
                for name in ("cols", "ctype"):
                    field = current.field(name)
                    if field is not None:
                        _require(field.receipt.sequence > self._sequence
                                 and field.receipt.received_uptime > self._input_at, "filament_value_unconfirmed")
                cols = current.field("cols")
                _require(cols is None or not cols.value or cols.value == (self.review.desired.tray_color,),
                         "filament_value_unconfirmed")
                self.state = "metadata_reported"
            except FilamentError:
                self.state = "unknown_after_input"
            return self.state

    def finish_waiting(self):
        with self._lock:
            if self.state == "awaiting_report":
                self.state = "unknown_after_input"
            return self.state
