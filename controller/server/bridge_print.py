"""Print jobs sent through the Studio Bambu bridge (Bambu's own library).

This is the iPad's equivalent of Bambu Studio's "Send print job". The iPad
builds the filament-to-slot mapping (and, for H2C, asks the printer for its
hotend mapping) exactly as Bambu Studio does; the controller checks that
request against the live printer status, records the job durably and asks
the bridge to send it once.

Safety rules kept here:
* A job is written to disk before anything is sent, and marked "sending"
  before the bridge is asked. A job ID is sent at most once: repeating a
  request returns the existing record and never sends again.
* There is no automatic retry. A job whose outcome cannot be known (bridge
  restart, controller restart, lost result) becomes "uncertain" and blocks
  further prints to that printer until the owner acknowledges it.
* Only one job can be in flight, and only while the printer reports an
  idle state with a fresh status. An idle printer reports rarely, so before
  checking, the controller asks for a full status report (the read-only
  "pushall" Bambu Studio sends when its Device page opens).
"""
import json
import re
import sqlite3
import threading
import time
import uuid

FRESH_SECONDS = 30
REFRESH_AFTER_SECONDS = 10
REFRESH_WAIT_SECONDS = 6
IDLE_STATES = frozenset({"IDLE", "FINISH", "FAILED"})
PRINTING_STATES = frozenset({"PREPARE", "RUNNING", "PAUSE", "SLICING"})
BLOCKING_STATES = ("accepted", "sending")
REQUEST_KEYS = frozenset({"schema_version", "controller_id", "session_id", "job_id", "artifact_id", "artifact_sha256",
                          "plate_index", "task_name", "mapping", "options"})
MAPPING_KEYS = frozenset({"ams_mapping", "ams_mapping2", "ams_mapping_info", "nozzle_mapping", "nozzles_info"})
OPTION_KEYS = frozenset({"use_ams", "bed_leveling", "flow_cali", "timelapse", "layer_inspect", "ext_change_assist",
                         "auto_bed_leveling", "auto_flow_cali", "auto_offset_cali", "extruder_cali_manual_mode"})
EXTERNAL_IDS = (254, 255)
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")


class BridgePrintError(Exception):
    def __init__(self, code, status=409):
        self.code, self.status = code, status
        super().__init__(code)


def _uuid(value):
    if type(value) is not str or UUID.fullmatch(value) is None:
        raise BridgePrintError("invalid_id", 400)
    return value


def _name(value):
    if type(value) is not str or not 1 <= len(value) <= 100 or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise BridgePrintError("invalid_task_name", 400)
    return value


def _array_text(value, *, empty_ok=False, ints=False):
    if type(value) is not str or len(value) > 16384:
        raise BridgePrintError("invalid_mapping", 400)
    if value == "":
        if empty_ok:
            return []
        raise BridgePrintError("invalid_mapping", 400)
    try:
        parsed = json.loads(value)
    except ValueError:
        raise BridgePrintError("invalid_mapping", 400) from None
    if type(parsed) is not list or len(parsed) > 64 or (ints and any(type(v) is not int for v in parsed)):
        raise BridgePrintError("invalid_mapping", 400)
    return parsed


def validate_request(value):
    """Exact request shape; returns the normalized request."""
    if type(value) is not dict or set(value) != REQUEST_KEYS or value["schema_version"] != 1:
        raise BridgePrintError("invalid_request", 400)
    for key in ("controller_id", "session_id", "job_id", "artifact_id"):
        _uuid(value[key])
    if type(value["artifact_sha256"]) is not str or re.fullmatch(r"[0-9a-f]{64}", value["artifact_sha256"]) is None:
        raise BridgePrintError("invalid_sha256", 400)
    if type(value["plate_index"]) is not int or not 1 <= value["plate_index"] <= 64:
        raise BridgePrintError("invalid_plate", 400)
    _name(value["task_name"])
    mapping, options = value["mapping"], value["options"]
    if type(mapping) is not dict or set(mapping) != MAPPING_KEYS:
        raise BridgePrintError("invalid_mapping", 400)
    trays = _array_text(mapping["ams_mapping"], ints=True)
    slots = _array_text(mapping["ams_mapping2"])
    info = _array_text(mapping["ams_mapping_info"])
    if not trays or len(slots) != len(trays) or len(info) != len(trays):
        raise BridgePrintError("invalid_mapping", 400)
    for slot in slots:
        if (type(slot) is not dict or set(slot) != {"ams_id", "slot_id"} or
                type(slot["ams_id"]) is not int or type(slot["slot_id"]) is not int):
            raise BridgePrintError("invalid_mapping", 400)
    for item in info:
        if type(item) is not dict:
            raise BridgePrintError("invalid_mapping", 400)
    _array_text(mapping["nozzle_mapping"], empty_ok=True, ints=True)
    _array_text(mapping["nozzles_info"], empty_ok=True)
    if type(options) is not dict or set(options) != OPTION_KEYS:
        raise BridgePrintError("invalid_options", 400)
    for key in ("use_ams", "bed_leveling", "flow_cali", "timelapse", "layer_inspect", "ext_change_assist"):
        if type(options[key]) is not bool:
            raise BridgePrintError("invalid_options", 400)
    for key in ("auto_bed_leveling", "auto_flow_cali", "auto_offset_cali"):
        if type(options[key]) is not int or not 0 <= options[key] <= 2:
            raise BridgePrintError("invalid_options", 400)
    if type(options["extruder_cali_manual_mode"]) is not int or not -1 <= options["extruder_cali_manual_mode"] <= 1:
        raise BridgePrintError("invalid_options", 400)
    return value


def check_mapping_against_printer(mapping, summary):
    """Every slot the job uses must exist and be loaded on the printer now."""
    units = {str(u.get("id")): u for u in (summary.get("ams_units") or []) if isinstance(u, dict)}
    slots = json.loads(mapping["ams_mapping2"])
    info = json.loads(mapping["ams_mapping_info"])
    externals = [t for t in (summary.get("external_spools") or []) if isinstance(t, dict)]
    used = 0
    for slot, item in zip(slots, info):
        ams_id, slot_id = slot["ams_id"], slot["slot_id"]
        if ams_id == 255 and slot_id == 255:
            continue  # project filament not used on this plate (Bambu sends 0xff/0xff)
        used += 1
        if ams_id in EXTERNAL_IDS:
            tray = next((t for t in externals if str(t.get("id")) == str(ams_id)), None)
        else:
            unit = units.get(str(ams_id))
            if unit is None:
                raise BridgePrintError("mapped_ams_missing")
            tray = next((t for t in unit.get("trays") or [] if str(t.get("id")) == str(slot_id)), None)
        if tray is None or not tray.get("tray_type"):
            raise BridgePrintError("mapped_slot_empty")
        wanted = item.get("filamentType")
        if wanted and str(tray.get("tray_type")).upper() != str(wanted).upper():
            raise BridgePrintError("mapped_material_mismatch")
    if used == 0:
        raise BridgePrintError("no_mapped_filament")


class BridgePrintJobs:
    """Durable job ledger plus the bridge event handling for print jobs."""

    def __init__(self, path, bridge, artifact_path, *, controller_id, session_id, wall=time.time, clock=time.monotonic,
                 refresh_wait=REFRESH_WAIT_SECONDS, fence=None):
        self.bridge, self.artifact_path = bridge, artifact_path
        # Read-only reverse fence from the LAN print ledger (a callable returning
        # a 409 code or None). Read outside this ledger's lock, never under it.
        self.fence = fence
        self.controller_id, self.session_id = controller_id, session_id
        self.wall, self.clock = wall, clock
        self.refresh_wait = refresh_wait
        self.lock = threading.RLock()
        self.db = sqlite3.connect(str(path), check_same_thread=False, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=FULL")
        self.db.execute("""CREATE TABLE IF NOT EXISTS bridge_print_jobs (
            job_id TEXT PRIMARY KEY, created_at REAL NOT NULL, updated_at REAL NOT NULL, state TEXT NOT NULL,
            artifact_id TEXT NOT NULL, artifact_sha256 TEXT NOT NULL, task_name TEXT NOT NULL,
            request_json TEXT NOT NULL, events_json TEXT NOT NULL, stage TEXT, return_code INTEGER,
            error TEXT, acknowledged INTEGER NOT NULL DEFAULT 0)""")
        self.mapping_waiters = {}
        self.last_mapping_query = None
        # A restart cannot know what happened to a job that was being sent.
        with self.lock:
            now = self.wall()
            self.db.execute("UPDATE bridge_print_jobs SET state='uncertain', error='controller_restarted', updated_at=? "
                            "WHERE state='sending'", (now,))
            self.db.execute("UPDATE bridge_print_jobs SET state='failed', error='not_sent', updated_at=? "
                            "WHERE state='accepted'", (now,))

    # ----- reads -----------------------------------------------------------------
    def _public(self, row):
        events = json.loads(row["events_json"])
        return {"schema_version": 1, "job_id": row["job_id"], "state": row["state"], "stage": row["stage"],
                "task_name": row["task_name"], "artifact_id": row["artifact_id"], "return_code": row["return_code"],
                "error": row["error"], "acknowledged": bool(row["acknowledged"]),
                "created_at": row["created_at"], "updated_at": row["updated_at"], "events": events[-20:]}

    def get(self, job_id):
        with self.lock:
            row = self.db.execute("SELECT * FROM bridge_print_jobs WHERE job_id=?", (_uuid(job_id),)).fetchone()
        if row is None:
            raise BridgePrintError("not_found", 404)
        return self._public(row)

    def blocking_job(self):
        with self.lock:
            row = self.db.execute("SELECT * FROM bridge_print_jobs WHERE state IN ('accepted','sending') OR "
                                  "(state='uncertain' AND acknowledged=0) ORDER BY created_at DESC LIMIT 1").fetchone()
        return None if row is None else self._public(row)

    def capability(self):
        """Small summary for /v1/status so the iPad knows whether it can print."""
        snapshot = self.bridge.snapshot()
        blocking = self.blocking_job()
        return {"schema_version": 1, "print_supported": bool(snapshot.get("print_supported")),
                "blocking_job_id": None if blocking is None else blocking["job_id"],
                "blocking_state": None if blocking is None else blocking["state"]}

    # ----- send -----------------------------------------------------------------------
    def submit(self, raw):
        request = validate_request(raw)
        if request["controller_id"] != self.controller_id or request["session_id"] != self.session_id:
            raise BridgePrintError("controller_changed")
        with self.lock:
            known = self.db.execute("SELECT 1 FROM bridge_print_jobs WHERE job_id=?", (request["job_id"],)).fetchone()
        if known is None:
            self._refresh_if_stale()
        # A LAN print in flight or unacknowledged blocks a bridge print too. The
        # LAN ledger takes its own lock, so it is read before this one.
        fenced = None
        if self.fence is not None:
            try:
                fenced = self.fence()
            except Exception:
                fenced = "printer_action_unresolved"   # fail closed
        with self.lock:
            existing = self.db.execute("SELECT * FROM bridge_print_jobs WHERE job_id=?", (request["job_id"],)).fetchone()
            if existing is not None:
                # Idempotent: the same job is never sent twice.
                if json.loads(existing["request_json"]) != request:
                    raise BridgePrintError("job_id_conflict")
                return self._public(existing), False
            if self.blocking_job() is not None:
                raise BridgePrintError("print_job_in_progress")
            if fenced is not None:
                raise BridgePrintError(fenced if fenced in ("print_job_in_progress", "printer_action_unresolved")
                                       else "printer_action_unresolved")
            snapshot = self.bridge.snapshot()
            if not snapshot.get("running") or not snapshot.get("server_connected") or not snapshot.get("print_supported"):
                raise BridgePrintError("printer_link_unavailable")
            age = snapshot.get("status_age_seconds")
            summary = snapshot.get("summary") or {}
            if age is None or age > FRESH_SECONDS:
                raise BridgePrintError("printer_status_stale")
            if summary.get("job_state") not in IDLE_STATES:
                raise BridgePrintError("printer_busy")
            check_mapping_against_printer(request["mapping"], summary)
            path = self.artifact_path(request["artifact_id"], request["artifact_sha256"])
            if path is None:
                raise BridgePrintError("artifact_missing")
            now = self.wall()
            self.db.execute("INSERT INTO bridge_print_jobs (job_id, created_at, updated_at, state, artifact_id, "
                            "artifact_sha256, task_name, request_json, events_json) VALUES (?,?,?,?,?,?,?,?,?)",
                            (request["job_id"], now, now, "accepted", request["artifact_id"], request["artifact_sha256"],
                             request["task_name"], json.dumps(request, sort_keys=True), "[]"))
            command = {"cmd": "start_print", "job_id": request["job_id"], "file": str(path),
                       "task_name": request["task_name"], "project_name": request["task_name"],
                       "preset_name": request["task_name"] + "_plate_" + str(request["plate_index"]),
                       "plate_index": request["plate_index"], **request["mapping"], **request["options"]}
            # Durably "sending" before the bridge sees the command: a crash from
            # here on is uncertain, never silently retried.
            self.db.execute("UPDATE bridge_print_jobs SET state='sending', updated_at=? WHERE job_id=?",
                            (self.wall(), request["job_id"]))
            written = self.bridge.send_command(command)
            if not written:
                self._finish(request["job_id"], "uncertain", error="bridge_write_failed")
            row = self.db.execute("SELECT * FROM bridge_print_jobs WHERE job_id=?", (request["job_id"],)).fetchone()
            return self._public(row), True

    def _refresh_if_stale(self):
        """Ask the printer for a full report when the copy is old, and wait
        briefly for it. Runs outside the lock: status arrives on the bridge
        reader thread. Read-only; the freshness check that follows decides."""
        snapshot = self.bridge.snapshot()
        age = snapshot.get("status_age_seconds")
        if not snapshot.get("running") or not snapshot.get("server_connected"):
            return
        if age is not None and age <= REFRESH_AFTER_SECONDS:
            return
        requested = self.clock()
        if not self.bridge.request("refresh"):
            return
        while self.clock() - requested < self.refresh_wait:
            time.sleep(0.2)
            age = self.bridge.snapshot().get("status_age_seconds")
            if age is not None and age < self.clock() - requested:
                return  # a report received after the request

    def acknowledge(self, job_id):
        with self.lock:
            row = self.db.execute("SELECT * FROM bridge_print_jobs WHERE job_id=?", (_uuid(job_id),)).fetchone()
            if row is None:
                raise BridgePrintError("not_found", 404)
            if row["state"] in BLOCKING_STATES:
                raise BridgePrintError("job_still_sending")
            self.db.execute("UPDATE bridge_print_jobs SET acknowledged=1, updated_at=? WHERE job_id=?", (self.wall(), job_id))
            return self._public(self.db.execute("SELECT * FROM bridge_print_jobs WHERE job_id=?", (job_id,)).fetchone())

    # ----- bridge events ------------------------------------------------------------
    def _append(self, job_id, event, stage=None):
        row = self.db.execute("SELECT events_json, state FROM bridge_print_jobs WHERE job_id=?", (job_id,)).fetchone()
        if row is None:
            return None
        events = json.loads(row["events_json"])
        events.append({k: event[k] for k in ("event", "stage", "status", "code", "message", "observed", "return_code", "at")
                       if k in event})
        self.db.execute("UPDATE bridge_print_jobs SET events_json=?, stage=COALESCE(?, stage), updated_at=? WHERE job_id=?",
                        (json.dumps(events[-100:]), stage, self.wall(), job_id))
        return row["state"]

    def _finish(self, job_id, state, *, return_code=None, error=None):
        self.db.execute("UPDATE bridge_print_jobs SET state=?, return_code=COALESCE(?, return_code), error=?, updated_at=? "
                        "WHERE job_id=?", (state, return_code, error, self.wall(), job_id))

    def handle_event(self, event):
        kind, job_id = event.get("event"), event.get("job_id")
        if kind == "nozzle_mapping":
            waiter = self.mapping_waiters.get(event.get("request_id"))
            if waiter is not None:
                waiter["reply"] = event.get("reply")
                waiter["done"].set()
            return
        if kind in ("nozzle_mapping_sent", "error") and "request_id" in event:
            # A query the bridge could not send ends now instead of timing out.
            failed = event.get("return_code") not in (0, None) if kind == "nozzle_mapping_sent" else True
            waiter = self.mapping_waiters.get(event.get("request_id"))
            if failed and waiter is not None:
                waiter["error"] = "mapping_send_failed"
                waiter["done"].set()
            return
        if type(job_id) is not str or UUID.fullmatch(job_id) is None:
            return
        with self.lock:
            state = self._append(job_id, event, stage=event.get("stage") if type(event.get("stage")) is str else None)
            if state is None or state not in BLOCKING_STATES:
                return
            if kind == "error":
                # Rejected by the bridge before the library was called: nothing sent.
                self._finish(job_id, "failed", error=str(event.get("code"))[:64])
            elif kind == "print_result":
                code = event.get("return_code")
                if code == 0:
                    self._finish(job_id, "sent", return_code=0)
                else:
                    reached = [e.get("status") for e in json.loads(self.db.execute(
                        "SELECT events_json FROM bridge_print_jobs WHERE job_id=?", (job_id,)).fetchone()[0])
                        if e.get("event") == "print_progress" and type(e.get("status")) is int]
                    # Past "sending" the printer may already have the job.
                    self._finish(job_id, "uncertain" if any(3 <= s <= 6 for s in reached) else "failed",
                                 return_code=code if type(code) is int else None, error="send_failed")

    def bridge_stopped(self):
        """The bridge process ended: anything still sending is uncertain."""
        with self.lock:
            self.db.execute("UPDATE bridge_print_jobs SET state='uncertain', error='bridge_stopped', updated_at=? "
                            "WHERE state IN ('accepted','sending')", (self.wall(),))

    def observe(self, summary):
        """A sent job becomes 'printing' once the printer reports it."""
        if not isinstance(summary, dict) or summary.get("job_state") not in PRINTING_STATES:
            return
        with self.lock:
            row = self.db.execute("SELECT job_id, task_name FROM bridge_print_jobs WHERE state='sent' "
                                  "ORDER BY created_at DESC LIMIT 1").fetchone()
            if row is not None and summary.get("job_name") in (row["task_name"], row["task_name"] + ".gcode.3mf",
                                                               row["task_name"] + ".3mf"):
                self._finish(row["job_id"], "printing")

    # ----- hotend mapping query --------------------------------------------------------------
    def nozzle_mapping(self, raw, timeout=15):
        if type(raw) is not dict or set(raw) != {"request_id", "body"} or type(raw["body"]) is not dict:
            raise BridgePrintError("invalid_request", 400)
        request_id = _uuid(raw["request_id"])
        now = self.clock()
        if self.last_mapping_query is not None and now - self.last_mapping_query < 3:
            raise BridgePrintError("mapping_rate_limited", 429)
        self.last_mapping_query = now
        waiter = {"done": threading.Event(), "reply": None, "error": None}
        self.mapping_waiters[request_id] = waiter
        try:
            if not self.bridge.send_command({"cmd": "nozzle_mapping", "request_id": request_id, "body": raw["body"]}):
                raise BridgePrintError("printer_link_unavailable")
            if not waiter["done"].wait(timeout):
                raise BridgePrintError("mapping_timeout", 504)
            if waiter["error"]:
                raise BridgePrintError(waiter["error"], 502)
            return {"request_id": request_id, "reply": waiter["reply"]}
        finally:
            self.mapping_waiters.pop(request_id, None)


def new_job_id():
    return str(uuid.uuid4())
