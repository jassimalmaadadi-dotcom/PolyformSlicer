"""LAN print jobs the Mac sends to the printer through the printer-link helper.

The iPad uploads a package with PUT /v1/artifacts/{id} and submits one
POST /v1/lan-prints. This ledger records the job, hands it to the pinned
helper (printer_link.PrinterLink), and follows it with the helper's events.
The helper uploads over FTPS and publishes Bambu's project_file once; it can
publish only with a one-time "go" token that this ledger issues.

Safety rules kept here (same model as bridge_print.py and the iPad's
StudioLANPrint):
* Durable record before upload: the row is written as "uploading"
  (WAL, synchronous=FULL) before the helper sees the start line.
* Durable record before the command: the go token is issued only after a
  compare-and-set has durably moved the row to "sending" with go_issued=1:
      UPDATE ... SET state='sending', go_issued=1
      WHERE job_id=? AND state='uploading' AND go_issued=0
  So there is at most one go per job, and none without a durable record.
* Never retried. A restart or a helper exit never issues a go again: any job
  left in "sending" becomes "uncertain", "sent" becomes "unconfirmed",
  "uploading" becomes "failed" (no go was issued, so nothing printed).
* A lost or unclear reply is "uncertain" and blocks new prints until the owner
  acknowledges it. Acknowledging only sets a flag; it never replays anything.
* Only one job at a time: new prints are blocked while any job is uploading,
  sending or sent, and while any uncertain, attention or unconfirmed job has
  not been acknowledged. By default (owner decision D4, recommended) the
  controller's jobs-ledger physical fence is honoured too, read-only. In
  turn, the jobs ledger's physical starts and bridge prints honour this
  ledger (fence_code, read through service.lan_print_block).
* Lock order: this ledger never calls into the controller service (fence,
  artifact lookup) while holding its own lock, and the service reads this
  ledger only without its own lock held. The two locks are never nested.
"""
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import threading
import time
from typing import NamedTuple

# Legacy relays needed a small one-request body. Chunk admission now carries
# the same bounded immutable print artifact; it does not widen archive limits.
LEGACY_PACKAGE_BYTES = 30 * 1024 * 1024
MAX_ARTIFACT_BYTES = 512 * 1024 * 1024
MAX_PACKAGE_BYTES = MAX_ARTIFACT_BYTES
LARGE_TRANSFER_HELPER_VERSION = "studio-printer-link-1.0.3-large-storage-20261025"
RACK_REVIEW_HELPER_VERSION = "studio-printer-link-1.0.4-rack-review"
FEED_REVIEW_HELPER_VERSION = "studio-printer-link-1.0.5-feed-review"
H2C_PRODUCT_HELPER_VERSION = "studio-printer-link-1.0.7-h2c-tools"
# The provisional 1.0.6 helper only understands the original product
# shape. It remains usable with ordinary v1 reviews, never enhanced tools.
FEED_HELPERS = (FEED_REVIEW_HELPER_VERSION, "studio-printer-link-1.0.6-h2c-product", H2C_PRODUCT_HELPER_VERSION)
RACK_HELPERS = (RACK_REVIEW_HELPER_VERSION, *FEED_HELPERS)
LARGE_HELPERS = (LARGE_TRANSFER_HELPER_VERSION, *RACK_HELPERS)
H2C_PRODUCT = "Bambu Lab H2C"
H2C_CODES = ("O1C", "O1C2", "O1C2-V2")


def h2c_nozzle_type(value):
    return type(value) is str and re.fullmatch("[A-Z0-9][SAXHEU][A-Z0-9]{2,30}", value) is not None


class H2CProductIdentity(NamedTuple):
    """Distinct from a (subscription, raw code) pair, even while proof is pending."""
    subscription: str
    eligible: bool


RACK_MODELS = {"N10": "Bambu Lab H3C", "N10-V2": "Bambu Lab H3C",
               "N11": "Bambu Lab P3C", "N11-V2": "Bambu Lab P3C"}
RACK_TRAYS = {"Bambu Lab H3C": (28, 9), "Bambu Lab P3C": (37, 7)}
REPORT_FRESH_MS = 5000
# Controller-side watchdogs. They only ever move a job to a safer state:
# no go was issued for an upload (failed); a go was issued (uncertain); a sent
# job that was never seen starting (unconfirmed, after the 25 minute watch).
UPLOAD_DEADLINE_SECONDS = 15 * 60
RESULT_DEADLINE_SECONDS = 60
WATCH_DEADLINE_SECONDS = 25 * 60 + 60
MAPPING_TIMEOUT_SECONDS = 15
MAPPING_INTERVAL_SECONDS = 3
# The helper's own hotend-query rules (LinkCommand.parse in the printer-link
# helper): a non-empty body with only these keys, at most 32 KiB as the helper
# encodes it, inside a command line of at most 64 KiB. Anything else the helper
# refuses (or drops unseen), so it is refused here before it is sent.
MAPPING_BODY_KEYS = frozenset({"version", "group_info", "calibration", "extrude_cali_manual_mode",
                               "filament_seq", "ams_mapping", "fila_info", "nozzle_info"})
MAPPING_BODY_BYTES = 32 * 1024
MAPPING_BODY_MARGIN = 512   # encoder differences (number spelling); keeps this side stricter
HELPER_LINE_BYTES = 64 * 1024
# Hotend-query failures the helper reports as {"event":"error","request_id":R,"code":C}.
# A refusal (busy, a print in progress, no credential) is 409, the helper's own
# timeout 504, anything else (printer unreachable, connection lost) 502.
MAPPING_ERROR_STATUS = {"mapping_busy": 409, "print_job_in_progress": 409, "credential_unavailable": 409,
                        "mapping_timeout": 504}

STATES = ("uploading", "sending", "sent", "printing", "completed", "attention", "unconfirmed", "failed", "uncertain")
ACTIVE_STATES = ("uploading", "sending", "sent")
UNRESOLVED_STATES = ("uncertain", "attention", "unconfirmed")
# Earlier mobile clients map the new completed state to uncertain. Let
# them dismiss that checked record without changing the host's verdict.
ACKNOWLEDGEABLE_STATES = ("uncertain", "attention", "unconfirmed", "failed", "completed")
VOIDED = "voided"   # tombstone for a lost POST reply; never a job

REQUEST_KEYS = frozenset({"job_id", "controller_id", "session_id", "artifact_id", "artifact_sha256",
                          "artifact_byte_count", "plate_index", "task_name", "options", "mapping"})
OPTION_KEYS = frozenset({"bed_leveling", "flow_calibration", "nozzle_offset_calibration", "timelapse", "use_ams"})
MAPPING_KEYS = frozenset({"ams_mapping", "ams_mapping2"})
RACK_REVIEW_KEYS = frozenset({"printer_model", "printer_serial_sha256", "feeds"})
RACK_FEED_KEYS = frozenset({"ams_id", "slot_id", "material", "color", "filament_id", "preset_id",
                           "nozzle_diameter_um", "nozzle_flow"})
NOT_SENT_STAGES = ("preflight", "upload", "command")
RESULT_OUTCOMES = ("sent", "refused", "unknown")
WATCH_STATES = ("preparing", "printing", "completed", "attention", "unconfirmed")

UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
SHA256 = re.compile(r"[0-9a-f]{64}")
CODE = re.compile(r"[a-z0-9_]{1,64}")
TOKEN = re.compile(r"[A-Za-z0-9_-]{16,128}")
PRINTER_FILE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,254}")
JOB_KEYS = ("job_id", "state", "stage", "upload_bytes", "total_bytes", "printer_file", "error", "acknowledged",
            "created_at", "updated_at")


class LanPrintError(Exception):
    def __init__(self, code, status=409):
        self.code, self.status = code, status
        super().__init__(code)


def _invalid():
    return LanPrintError("invalid_request", 400)


def _uuid(value):
    if type(value) is not str or UUID.fullmatch(value) is None:
        raise _invalid()
    return value


def _int(value, low, high):
    if type(value) is not int or not low <= value <= high:
        raise _invalid()
    return value


def _ints(value, low, high, *, minimum, maximum=64):
    if type(value) is not list or not minimum <= len(value) <= maximum:
        raise _invalid()
    for item in value:
        _int(item, low, high)
    return value


def validate_request(value):
    """Exact request shape (types and ranges as StudioLANPrinter.Request)."""
    if type(value) is not dict or set(value) not in (REQUEST_KEYS, REQUEST_KEYS | {"rack_review"}, REQUEST_KEYS | {"feed_review"}):
        raise _invalid()
    for key in ("job_id", "controller_id", "session_id", "artifact_id"):
        _uuid(value[key])
    if type(value["artifact_sha256"]) is not str or SHA256.fullmatch(value["artifact_sha256"]) is None:
        raise _invalid()
    _int(value["artifact_byte_count"], 1, MAX_ARTIFACT_BYTES)
    _int(value["plate_index"], 1, 64)
    name = value["task_name"]
    if type(name) is not str or not 1 <= len(name) <= 100 or any(ord(c) < 32 or ord(c) == 127 for c in name):
        raise _invalid()
    options = value["options"]
    if type(options) is not dict or set(options) != OPTION_KEYS:
        raise _invalid()
    for key in ("bed_leveling", "flow_calibration", "nozzle_offset_calibration"):
        _int(options[key], 0, 2)
    for key in ("timelapse", "use_ams"):
        if type(options[key]) is not bool:
            raise _invalid()
    mapping = value["mapping"]
    if type(mapping) is not dict or set(mapping) not in (MAPPING_KEYS, MAPPING_KEYS | {"nozzle_mapping"}):
        raise _invalid()
    trays = _ints(mapping["ams_mapping"], -1, 1023, minimum=1)
    slots = mapping["ams_mapping2"]
    if type(slots) is not list or len(slots) != len(trays):
        raise _invalid()
    for slot in slots:
        if type(slot) is not dict or set(slot) != {"ams_id", "slot_id"}:
            raise _invalid()
        _int(slot["ams_id"], 0, 255)
        _int(slot["slot_id"], 0, 255)
    if mapping.get("nozzle_mapping") is not None:
        _ints(mapping["nozzle_mapping"], -1, 255, minimum=0)
    if "feed_review" in value:
        _validate_feed_review(value["feed_review"], value)
    if "rack_review" in value:
        _validate_rack_review(value["rack_review"], options, mapping, trays, slots)
    return value


def _validate_feed_review(review, request):
    """The proof belongs to this exact archive, plate, subscription and mapping."""
    if type(review) is not dict:
        raise _invalid()
    product = _int(review.get("schema_version"), 1, 2) == 2
    keys = {"schema_version", "printer_serial_sha256", "subscription_id",
            "artifact_sha256", "plate_index", "feeds", "tools", "nozzle_mapping"}
    if set(review) != keys | {"product_name" if product else "printer_type"}:
        raise _invalid()
    if product:
        if review["product_name"] != H2C_PRODUCT:
            raise _invalid()
    elif type(review["printer_type"]) is not str or not re.fullmatch(r"[A-Z0-9-]{2,16}", review["printer_type"]):
        raise _invalid()
    _uuid(review["subscription_id"])
    _int(review["plate_index"], request["plate_index"], request["plate_index"])
    if (type(review["printer_serial_sha256"]) is not str or not SHA256.fullmatch(review["printer_serial_sha256"])
            or review["artifact_sha256"] != request["artifact_sha256"]):
        raise _invalid()
    slots = request["mapping"]["ams_mapping2"]
    trays = request["mapping"]["ams_mapping"]
    nozzle_map = _ints(review["nozzle_mapping"], -1, 255, minimum=0)
    if nozzle_map != (request["mapping"].get("nozzle_mapping") or []):
        raise _invalid()
    if (type(review["tools"]) is not list or not 1 <= len(review["tools"]) <= 32 or
            type(review["feeds"]) is not list or not 1 <= len(review["feeds"]) <= len(slots)):
        raise _invalid()
    tools, actual_ids = set(), set()
    enhanced = product or any(type(t) is dict and "nozzle_type" in t for t in review["tools"])
    if enhanced and not product and review["printer_type"] not in H2C_CODES:
        raise _invalid()
    keys = {"id", "diameter_um"} | ({"nozzle_type", "actual_id"} if enhanced else set())
    for tool in review["tools"]:
        if type(tool) is not dict or set(tool) != keys:
            raise _invalid()
        tools.add(_int(tool["id"], 0, 255))
        if enhanced:
            actual = _int(tool["actual_id"], 0, 31)
            if (not h2c_nozzle_type(tool["nozzle_type"]) or actual in actual_ids
                    or actual != tool["id"] and not (actual == 0 and 16 <= tool["id"] <= 31)):
                raise _invalid()
            actual_ids.add(actual)
        _int(tool["diameter_um"], 100, 1000)
    if len(tools) != len(review["tools"]) or set(nozzle_map) - {-1} - tools:
        raise _invalid()
    seen, uses_ams = set(), False
    for feed in review["feeds"]:
        if type(feed) is not dict or set(feed) != {"index", "ams_id", "slot_id", "physical", "material", "color"}:
            raise _invalid()
        index = _int(feed["index"], 0, len(slots)-1)
        ams, slot = _int(feed["ams_id"], 0, 255), _int(feed["slot_id"], 0, 3)
        physical = _int(feed["physical"], 0, 1)
        external = ams in (254, 255)
        legacy = -1 if external else (ams if ams >= 128 else ams * 4) + slot
        color, material = feed["color"], feed["material"]
        if (index in seen or slots[index] != {"ams_id": ams, "slot_id": slot} or trays[index] != legacy
                or not nozzle_map and physical not in tools
                or external and (slot != 0 or len(review["feeds"]) != 1)
                or type(material) is not str or not material.strip() or not re.fullmatch(r"[ -~]{1,100}", material)
                or type(color) is not str or (color != "" or not external)
                and not re.fullmatch(r"#[0-9A-F]{6}(?:[0-9A-F]{2})?", color)):
            raise _invalid()
        seen.add(index)
        uses_ams |= not external
    if enhanced:
        mapped = set(nozzle_map) - {-1} if nozzle_map else {1}  # Unmapped H2C is static left.
        if (tools != mapped or any(i not in (0, 1) and not 16 <= i <= 31 for i in tools)
                or {int(i == 1) for i in tools} != {f["physical"] for f in review["feeds"]}
                or any(f["ams_id"] >= 254 for f in review["feeds"])):
            raise _invalid()
    if uses_ams != request["options"]["use_ams"] or any(
            idx not in seen and (trays[idx] != -1 or slot != {"ams_id": 255, "slot_id": 255})
            for idx, slot in enumerate(slots)):
        raise _invalid()


def _validate_rack_review(review, options, mapping, trays, slots):
    if type(review) is not dict or set(review) != RACK_REVIEW_KEYS:
        raise _invalid()
    model, serial, feeds = review["printer_model"], review["printer_serial_sha256"], review["feeds"]
    if (type(model) is not str or model not in RACK_TRAYS or type(serial) is not str or SHA256.fullmatch(serial) is None
            or options["use_ams"] is not True or mapping.get("nozzle_mapping") is not None):
        raise _invalid()
    if model == "Bambu Lab H3C" and options["flow_calibration"] != 0:
        raise _invalid()
    base, capacity = RACK_TRAYS[model]
    if type(feeds) is not list or not 1 <= len(feeds) <= capacity:
        raise _invalid()
    selected = set()
    diameters = set()
    for feed in feeds:
        if type(feed) is not dict or set(feed) != RACK_FEED_KEYS:
            raise _invalid()
        ams, slot = _int(feed["ams_id"], 32, 63), _int(feed["slot_id"], 0, capacity - 1)
        diameter = _int(feed["nozzle_diameter_um"], 1, 1000)
        if diameter not in (200, 400, 600, 800):
            raise _invalid()
        diameters.add(diameter)
        _int(feed["nozzle_flow"], 0, 1)
        for key in ("material", "filament_id", "preset_id"):
            field = feed[key]
            if (type(field) is not str or not (1 if key == "material" else 0) <= len(field) <= 100
                    or any(not 32 <= ord(character) < 127 for character in field)):
                raise _invalid()
        if type(feed["color"]) is not str or re.fullmatch(r"#[0-9A-F]{6}(?:[0-9A-F]{2})?", feed["color"]) is None:
            raise _invalid()
        selected.add((ams, slot))
    if len(selected) != len(feeds) or len(diameters) != 1:
        raise _invalid()
    used = set()
    for tray, slot in zip(trays, slots):
        address = (slot["ams_id"], slot["slot_id"])
        if tray == -1 and address == (255, 255):
            continue
        if tray != base + address[1] or address not in selected or address in used:
            raise _invalid()
        used.add(address)
    if used != selected:
        raise _invalid()


def _canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)


def _code(value, fallback):
    return value if type(value) is str and CODE.fullmatch(value) else fallback


def _text(value, limit=160):
    if type(value) is not str:
        return None
    cleaned = "".join(c for c in value if 32 <= ord(c) < 127)[:limit]
    return cleaned or None


def _printer_file(value):
    return value if type(value) is str and PRINTER_FILE.fullmatch(value) and ".." not in value else None


def open_private_database(path):
    """The ledger file is created 0600 (as service.py creates jobs.sqlite3)."""
    path = Path(path)
    if not path.exists():
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        os.close(fd)
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600:
        raise LanPrintError("private_database_required", 500)
    db = sqlite3.connect(str(path), check_same_thread=False, isolation_level=None)
    db.row_factory = sqlite3.Row
    if str(db.execute("PRAGMA journal_mode=WAL").fetchone()[0]).lower() != "wal":
        db.close()
        raise LanPrintError("private_database_required", 500)
    db.execute("PRAGMA synchronous=FULL")
    return db


class LanPrintJobs:
    """Durable LAN print ledger plus the helper event handling."""

    _open_database = staticmethod(open_private_database)

    def __init__(self, path, link, *, enabled, artifact_lookup, controller_id, session_id, fence=None,
                 max_package_bytes=MAX_PACKAGE_BYTES, wall=time.time, clock=time.monotonic, printer_serial_sha256=None,
                 mutation_fence=None, rack_printer_model=None, rack_fence=None, a1_version_printer_type=None, feed_identity=None):
        self.feed_identity = feed_identity
        self.mutation_fence = mutation_fence
        self.rack_printer_model = rack_printer_model
        self.rack_fence = rack_fence
        self.a1_version_printer_type = a1_version_printer_type
        self.link = link                        # printer_link.PrinterLink, or None when disabled
        self.enabled = enabled is True and link is not None
        # Lowercase SHA-256 of the printer serial the helper is configured for
        # (never the serial itself); anything else is treated as unknown.
        self.printer_serial_sha256 = (printer_serial_sha256 if type(printer_serial_sha256) is str and
                                      SHA256.fullmatch(printer_serial_sha256) else None)
        self.artifact_lookup = artifact_lookup  # artifact_id -> {"sha256","byte_count","plates","path"} or None
        self.fence = fence                      # read-only jobs-ledger fence (D4); None turns it off
        self.controller_id, self.session_id = controller_id, session_id
        self.max_package_bytes = max_package_bytes
        self.wall, self.clock = wall, clock
        self.lock = threading.RLock()
        self.started = {}                       # helper generation, A1 model and optional roster check
        self.claim_operation = None
        self.secondary = False
        self.go_sent = set()                    # in-process second guard: one go per job
        self.deadlines = {}                     # job_id -> (state, monotonic deadline)
        self.progress_written = {}              # job_id -> monotonic time of the last progress write
        self.mapping_waiters = {}
        self.last_mapping_query = None
        self.db = self._open_database(path)
        self.db.execute("""CREATE TABLE IF NOT EXISTS lan_print_jobs (
            job_id TEXT PRIMARY KEY, created_at REAL NOT NULL, updated_at REAL NOT NULL, state TEXT NOT NULL,
            stage TEXT, go_issued INTEGER NOT NULL DEFAULT 0, artifact_id TEXT, artifact_sha256 TEXT,
            plate_index INTEGER, task_name TEXT, request_json TEXT, upload_bytes INTEGER NOT NULL DEFAULT 0,
            total_bytes INTEGER NOT NULL DEFAULT 0, printer_file TEXT, error TEXT, err_code INTEGER,
            acknowledged INTEGER NOT NULL DEFAULT 0, events_json TEXT NOT NULL DEFAULT '[]')""")
        # A restart cannot know what happened to a job in flight, and never
        # issues a go again. Upload alone printed nothing (no go was issued).
        with self.lock:
            self._settle_in_flight("controller_restarted")

    def enable_secondary_history(self):
        with self.lock:
            self.db.execute("CREATE TABLE IF NOT EXISTS secondary_print_terminal "
                            "(job_id TEXT PRIMARY KEY, observed_at REAL NOT NULL)")
            self.secondary = True

    def observe_secondary_terminal(self, observed_at):
        # An independent terminal-state observation clears only the upgrade
        # fence. It never means job completion and never rewrites print history.
        with self.lock:
            if self.secondary and 0 <= self.wall() - observed_at < 30:
                self.db.execute("INSERT OR IGNORE INTO secondary_print_terminal "
                                "SELECT job_id, ? FROM lan_print_jobs WHERE state='printing' AND updated_at < ?",
                                (observed_at, observed_at))

    def awaiting_secondary_terminal(self):
        with self.lock:
            return self.secondary and self.db.execute(
                "SELECT 1 FROM lan_print_jobs AS j WHERE state='printing' AND NOT EXISTS "
                "(SELECT 1 FROM secondary_print_terminal AS s WHERE s.job_id=j.job_id "
                "AND s.observed_at > j.updated_at AND s.observed_at <= ?) LIMIT 1", (self.wall(),)).fetchone() is not None

    def close(self):
        with self.lock:
            self.db.close()

    def _settle_in_flight(self, reason):
        """Restart or helper exit: uploading -> failed (no go was issued),
        sending -> uncertain, sent -> unconfirmed. A row that somehow holds a
        go while still "uploading" is treated as sending: never as not sent."""
        for state, target, go in (("uploading", "uncertain", 1), ("uploading", "failed", 0),
                                  ("sending", "uncertain", None), ("sent", "unconfirmed", None)):
            sql, args = "SELECT job_id FROM lan_print_jobs WHERE state=?", [state]
            if go is not None:
                sql += " AND go_issued=?"
                args.append(go)
            for row in self.db.execute(sql, args).fetchall():
                self._transition(row["job_id"], target, error=reason, event={"event": reason}, only_from=state)

    # ----- rows ----------------------------------------------------------------------
    def _row(self, job_id):
        return self.db.execute("SELECT * FROM lan_print_jobs WHERE job_id=?", (job_id,)).fetchone()

    def _public(self, row, *, events=True):
        job = {"job_id": row["job_id"], "state": row["state"], "stage": row["stage"],
               "upload_bytes": row["upload_bytes"], "total_bytes": row["total_bytes"],
               "printer_file": row["printer_file"], "error": row["error"], "acknowledged": bool(row["acknowledged"]),
               "created_at": row["created_at"], "updated_at": row["updated_at"]}
        if events:
            job["events"] = json.loads(row["events_json"])[-20:]
        return job

    def _append(self, job_id, event):
        row = self._row(job_id)
        if row is None:
            return
        events = json.loads(row["events_json"])
        entry = {"event": event["event"], "at": self.wall()}
        for key in ("stage", "state", "code", "outcome", "err_code", "reason", "confirmed_bytes"):
            if event.get(key) is not None:
                entry[key] = event[key]
        events.append(entry)
        self.db.execute("UPDATE lan_print_jobs SET events_json=?, updated_at=? WHERE job_id=?",
                        (json.dumps(events[-100:]), self.wall(), job_id))

    def _transition(self, job_id, state, *, error=None, stage=None, err_code=None, event=None, only_from=None):
        """Move one job; with only_from, a compare-and-set on the current state."""
        sql = ("UPDATE lan_print_jobs SET state=?, error=COALESCE(?, error), stage=COALESCE(?, stage), "
               "err_code=COALESCE(?, err_code), updated_at=? WHERE job_id=?")
        args = [state, error, stage, err_code, self.wall(), job_id]
        if only_from is not None:
            sql += " AND state=?"
            args.append(only_from)
        changed = self.db.execute(sql, args).rowcount == 1
        if changed:
            self.deadlines.pop(job_id, None)
            if event is not None:
                self._append(job_id, {**event, "state": state})
        return changed

    def _blocking_row(self):
        return self.db.execute(
            "SELECT * FROM lan_print_jobs WHERE state IN ('uploading','sending','sent') OR "
            "(state IN ('uncertain','attention','unconfirmed') AND acknowledged=0) "
            "ORDER BY created_at DESC LIMIT 1").fetchone()

    def _expire(self):
        now = self.clock()
        for job_id, (state, deadline) in list(self.deadlines.items()):
            if now < deadline:
                continue
            self.deadlines.pop(job_id, None)
            target, error = {"uploading": ("failed", "upload_timeout"), "sending": ("uncertain", "result_timeout"),
                             "sent": ("unconfirmed", "watch_timeout")}[state]
            self._transition(job_id, target, error=error, event={"event": error}, only_from=state)

    def _deadline(self, job_id, state, seconds):
        self.deadlines[job_id] = (state, self.clock() + seconds)

    # ----- reads ---------------------------------------------------------------------
    def get(self, job_id):
        with self.lock:
            self._expire()
            row = self._row(_uuid(job_id))
        if row is None or row["state"] == VOIDED:
            raise LanPrintError("not_found", 404)
        return self._public(row)

    def blocking_job(self):
        with self.lock:
            self._expire()
            row = self._blocking_row()
        return None if row is None else self._public(row)

    def fence_code(self):
        """Reverse fence for the controller's other print paths (jobs-ledger
        physical starts, bridge prints): print_job_in_progress while a LAN job
        is uploading, sending or sent; printer_action_unresolved while an
        uncertain, attention or unconfirmed one is not acknowledged; else None.

        Strictly read-only (no watchdog expiry, so an overdue job keeps
        blocking until this ledger's own reads settle it). It takes only this
        ledger's lock: callers must not hold the controller service lock or
        the bridge ledger lock, as this ledger reads those outside its own."""
        with self.lock:
            row = self._blocking_row()
        if row is None:
            return None
        return "print_job_in_progress" if row["state"] in ACTIVE_STATES else "printer_action_unresolved"

    def helper_state(self):
        if not self.enabled:
            return "unavailable"
        return self.link.helper_state()

    def maximum_package_bytes(self):
        try: large = self.link.snapshot().get("version") in LARGE_HELPERS
        except (AttributeError, TypeError, ValueError): large = False
        return min(self.max_package_bytes, MAX_PACKAGE_BYTES if large else LEGACY_PACKAGE_BYTES)

    def _feed_review_available(self, *, product=False):
        try:
            return (self.enabled and self.feed_identity is not None
                    and self.link.snapshot().get("version") in ((H2C_PRODUCT_HELPER_VERSION,) if product else FEED_HELPERS))
        except (AttributeError, TypeError, ValueError):
            return False

    def _feed_blocked(self, review):
        identity = self.feed_identity() if self.feed_identity is not None else None
        if review is None:
            # A product-only session must never fall back to unreviewed printing.
            return isinstance(identity, H2CProductIdentity)
        product = review["schema_version"] == 2
        expected = (H2CProductIdentity(review["subscription_id"], True) if product else
                    (review["subscription_id"], review["printer_type"]))
        return (not self._feed_review_available(product=product or "nozzle_type" in review["tools"][0])
                or review["printer_serial_sha256"] != self.printer_serial_sha256 or identity != expected)

    def _rack_review_available(self):
        if not self.enabled or self.rack_printer_model is None or self.rack_fence is None:
            return False
        try:
            return self.link.snapshot().get("version") in RACK_HELPERS
        except (AttributeError, TypeError, ValueError):
            return False

    def _rack_review_blocked(self, review):
        return (not self._rack_review_available() or review["printer_serial_sha256"] != self.printer_serial_sha256
                or self.rack_printer_model() != review["printer_model"])

    def _a1_project_model(self):
        model = self.a1_version_printer_type() if self.a1_version_printer_type is not None else None
        return model if model in ("N1", "N2S") else None

    def status(self):
        """The /v1/status "lan_print" value. Never a capabilities boolean.

        printer_serial_sha256 (the printer the helper drives, as a digest) is
        present only while LAN printing is enabled and the digest is known."""
        with self.lock:
            self._expire()
            blocking = self._blocking_row()
            active = blocking or self.db.execute(
                "SELECT * FROM lan_print_jobs WHERE state != ? ORDER BY created_at DESC LIMIT 1", (VOIDED,)).fetchone()
        result = {"enabled": self.enabled, "helper": self.helper_state(), "max_package_bytes": self.maximum_package_bytes(),
                  "blocking_job_id": None if blocking is None else blocking["job_id"],
                  "blocking_state": None if blocking is None else blocking["state"],
                  "active": None if active is None else self._public(active, events=False)}
        if self.enabled and self.printer_serial_sha256 is not None:
            result["printer_serial_sha256"] = self.printer_serial_sha256
            if self._feed_review_available():
                result["feed_review"] = 1
            if self._rack_review_available():
                result["rack_print_review"] = 1
                rack_model = self.rack_printer_model()
                if rack_model is not None:
                    result["rack_printer_model"] = rack_model
        return result

    # ----- submit ----------------------------------------------------------------------
    def _existing(self, request):
        row = self._row(request["job_id"])
        if row is None:
            return None
        if row["state"] == VOIDED:
            raise LanPrintError("job_voided")
        if row["request_json"] != _canonical(request):
            raise LanPrintError("job_id_conflict")
        return self._public(row)

    def submit(self, raw, *, authorized=None):
        """Returns (job, created). Never blocks on the printer."""
        request = validate_request(raw)
        if authorized is not None:
            authorized.require("print", request["job_id"], creating=True)
        with self.lock:
            existing = self._existing(request)
        if existing is not None:
            if authorized is not None and not authorized.owns("print", request["job_id"]):
                raise LanPrintError("feed_review_changed")
            return existing, False   # idempotent: the same job is never started twice
        if not self.enabled:
            raise LanPrintError("lan_print_disabled")
        if request["controller_id"] != self.controller_id or request["session_id"] != self.session_id:
            raise LanPrintError("controller_changed")
        feed_review = request.get("feed_review")
        if self._feed_blocked(feed_review):
            raise LanPrintError("feed_review_changed")
        rack_review = request.get("rack_review")
        if rack_review is not None and self._rack_review_blocked(rack_review):
            raise LanPrintError("rack_review_unavailable")
        if authorized is not None and (not authorized() or feed_review is None and rack_review is None):
            raise LanPrintError("feed_review_changed")
        if self.claim_operation is not None:
            self.claim_operation("print", request["job_id"], authorized)
        a1_model = self._a1_project_model() if rack_review is None else None
        # Read-only jobs-ledger fence (D4) and artifact record, both read outside
        # this ledger's lock: they take the controller service lock, which is
        # never taken while this one is held (the service, and the supervisor
        # through service.status(), take this lock; the reverse order would
        # deadlock). Every decision is still made under this lock below, in
        # the same order as before, and nothing is inserted unless all pass.
        fence = self.rack_fence if rack_review is not None else self.fence
        fenced = fence() if fence is not None else None
        record = self.artifact_lookup(request["artifact_id"])
        with self.lock:
            existing = self._existing(request)
            if existing is not None:
                return existing, False
            self._expire()
            if self._blocking_row() is not None:
                raise LanPrintError("print_job_in_progress")
            if fenced is not None:
                raise LanPrintError(fenced if fenced in ("print_job_in_progress", "printer_action_unresolved")
                                    else "printer_action_unresolved")
            helper = self.link.helper_state()
            if helper == "credential_unavailable":
                raise LanPrintError("credential_unavailable")
            generation = self.link.ready_generation()
            if helper != "ready" or generation is None:
                raise LanPrintError("printer_link_unavailable")
            if request["artifact_byte_count"] > self.maximum_package_bytes():
                raise LanPrintError("package_too_large")
            if (type(record) is not dict or record.get("sha256") != request["artifact_sha256"] or
                    record.get("byte_count") != request["artifact_byte_count"] or record.get("path") is None):
                raise LanPrintError("artifact_missing")
            if request["plate_index"] not in (record.get("plates") or []):
                raise LanPrintError("plate_not_in_artifact")
            now = self.wall()
            # Durable record before upload: the helper sees nothing before this row.
            self.db.execute(
                "INSERT INTO lan_print_jobs (job_id, created_at, updated_at, state, stage, artifact_id, artifact_sha256, "
                "plate_index, task_name, request_json, total_bytes, events_json) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                (request["job_id"], now, now, "uploading", "preflight", request["artifact_id"],
                 request["artifact_sha256"], request["plate_index"], request["task_name"], _canonical(request),
                 request["artifact_byte_count"], json.dumps([{"event": "accepted", "at": now, "state": "uploading"}])))
            self.started[request["job_id"]] = (generation, a1_model, authorized)
            self._deadline(request["job_id"], "uploading", UPLOAD_DEADLINE_SECONDS)
        mapping = {k: v for k, v in request["mapping"].items() if v is not None}
        command = {"cmd": "start", "job_id": request["job_id"], "artifact_path": str(record["path"]),
                   "artifact_sha256": request["artifact_sha256"], "artifact_byte_count": request["artifact_byte_count"],
                   "plate_index": request["plate_index"],
                   "project": {"task_name": request["task_name"], "options": dict(request["options"]), "mapping": mapping}}
        if feed_review is not None:
            command["project"]["feed_review"] = feed_review
        if rack_review is not None:
            command["project"]["rack_review"] = rack_review
        if a1_model is not None:
            command["project"]["a1_version_printer_type"] = a1_model
        if self._feed_blocked(feed_review) or self._mutation_blocked(rack_review, a1_model, authorized):
            with self.lock:
                self._transition(request["job_id"], "failed", error="printer_identity_unavailable",
                                 event={"event": "start_not_delivered"}, only_from="uploading")
            return self.get(request["job_id"]), True
        if not self.link.send(command, generation=generation):
            # The helper never got the start, so it cannot upload or publish.
            with self.lock:
                self._transition(request["job_id"], "failed", error="printer_link_unavailable",
                                 event={"event": "start_not_delivered"}, only_from="uploading")
        with self.lock:
            return self._public(self._row(request["job_id"])), True

    # ----- void / acknowledge ------------------------------------------------------------
    def void(self, job_id, *, authorized=None):
        """Tombstone for a lost POST reply. Returns {"voided": True} or {"job": Job}."""
        job_id = _uuid(job_id)
        if self.claim_operation is not None:
            self.claim_operation("print", job_id, authorized)
        with self.lock:
            row = self._row(job_id)
            if row is None:
                now = self.wall()
                self.db.execute("INSERT INTO lan_print_jobs (job_id, created_at, updated_at, state, events_json) "
                                "VALUES (?,?,?,?,?)", (job_id, now, now, VOIDED,
                                                       json.dumps([{"event": "voided", "at": now}])))
                return {"voided": True}
            if row["state"] == VOIDED:
                return {"voided": True}
            self._expire()
            return {"job": self._public(self._row(job_id))}

    def acknowledge(self, job_id, body):
        if type(body) is not dict or body != {"checked": True}:
            raise _invalid()
        job_id = _uuid(job_id)
        with self.lock:
            self._expire()
            row = self._row(job_id)
            if row is None or row["state"] == VOIDED:
                raise LanPrintError("not_found", 404)
            if row["state"] not in ACKNOWLEDGEABLE_STATES:
                raise LanPrintError("job_still_sending")
            if not row["acknowledged"]:
                self.db.execute("UPDATE lan_print_jobs SET acknowledged=1, updated_at=? WHERE job_id=?", (self.wall(), job_id))
                self._append(job_id, {"event": "acknowledged"})
            return self._public(self._row(job_id))

    # ----- helper events -------------------------------------------------------------------
    def handle_event(self, event, generation=None):
        kind = event.get("event")
        if kind == "nozzle_mapping":
            self._mapping_reply(event)
            return
        if kind == "error":
            # Only a hotend-query failure (it names its request_id). An error
            # never touches a print job: jobs end by not_sent or result.
            self._mapping_error(event)
            return
        job_id = event.get("job_id")
        if type(job_id) is not str or UUID.fullmatch(job_id) is None:
            return
        if kind == "upload_progress":
            self._progress(job_id, event)
        elif kind == "ready":
            self._ready(job_id, event, generation)
        elif kind == "not_sent":
            self._not_sent(job_id, event)
        elif kind == "result":
            self._result(job_id, event)
        elif kind == "watch":
            self._watch(job_id, event)

    def _note_file(self, job_id, event):
        name = _printer_file(event.get("printer_file"))
        if name is not None:
            self.db.execute("UPDATE lan_print_jobs SET printer_file=? WHERE job_id=?", (name, job_id))

    def _progress(self, job_id, event):
        confirmed = event.get("confirmed_bytes")
        if type(confirmed) is not int or confirmed < 0:
            return
        with self.lock:
            row = self._row(job_id)
            if row is None or row["state"] != "uploading":
                return
            self._note_file(job_id, event)
            value = min(max(confirmed, row["upload_bytes"]), row["total_bytes"])
            last = self.progress_written.get(job_id)
            if value == row["upload_bytes"] or (value < row["total_bytes"] and last is not None and
                                                self.clock() - last < 0.5):
                return
            self.progress_written[job_id] = self.clock()
            self.db.execute("UPDATE lan_print_jobs SET upload_bytes=?, stage='upload', updated_at=? WHERE job_id=?",
                            (value, self.wall(), job_id))

    def _fail_before_go(self, job_id, error, event):
        # No go was issued, so the helper cannot have published: failed.
        changed = self.db.execute("UPDATE lan_print_jobs SET state='failed', error=?, updated_at=? "
                                  "WHERE job_id=? AND state='uploading' AND go_issued=0",
                                  (error, self.wall(), job_id)).rowcount == 1
        if changed:
            self.deadlines.pop(job_id, None)
            self._append(job_id, {**event, "state": "failed", "code": error})

    def _ready(self, job_id, event, generation):
        token = event.get("token")
        age = event.get("report_age_ms")
        with self.lock:
            row = self._row(job_id)
            if row is None or row["state"] != "uploading" or row["go_issued"] or job_id in self.go_sent:
                return
            started = self.started.get(job_id)
            if started is None or started[0] != generation:
                return  # not started by this helper process; it gets no go
            a1_model, authorized = started[1:]
            self._note_file(job_id, event)
            self.db.execute("UPDATE lan_print_jobs SET upload_bytes=total_bytes WHERE job_id=?", (job_id,))
            if type(token) is not str or TOKEN.fullmatch(token) is None:
                self._fail_before_go(job_id, "helper_protocol_error", {"event": "ready"})
                return
            if type(age) is not int or not 0 <= age < REPORT_FRESH_MS:
                self._fail_before_go(job_id, "printer_status_stale", {"event": "ready"})
                return
            stored_request = json.loads(row["request_json"])
            rack_review = stored_request.get("rack_review")
            feed_review = stored_request.get("feed_review")
        fence = self.rack_fence if rack_review is not None else self.fence
        fenced = fence() if fence is not None else None
        with self.lock:
            if fenced is not None:
                self._fail_before_go(job_id, "printer_action_unresolved", {"event": "ready"})
                return
            if not self.enabled or job_id in self.go_sent:
                return
            # Durable record before the command, by compare-and-set.
            issued = self.db.execute(
                "UPDATE lan_print_jobs SET state='sending', go_issued=1, stage='command', updated_at=? "
                "WHERE job_id=? AND state='uploading' AND go_issued=0", (self.wall(), job_id)).rowcount == 1
            if not issued:
                return
            self.go_sent.add(job_id)
            self.deadlines[job_id] = ("sending", self.clock() + RESULT_DEADLINE_SECONDS)
            self._append(job_id, {"event": "ready", "state": "sending"})
        if self._feed_blocked(feed_review) or self._mutation_blocked(rack_review, a1_model, authorized):
            with self.lock:
                self._transition(job_id, "failed", error="printer_identity_unavailable",
                                 event={"event": "go_not_delivered"}, only_from="sending")
            return
        written = self.link.send({"cmd": "send", "job_id": job_id, "token": token}, generation=generation)
        if not written:
            with self.lock:
                self._transition(job_id, "uncertain", error="helper_write_failed",
                                 event={"event": "go_not_delivered"}, only_from="sending")

    def operation_authorized(self, identifier):
        with self.lock:
            bound = self.started.get(identifier)
        return bound is not None and (bound[2] is None or bound[2]())

    def _mutation_blocked(self, rack_review, a1_model, authorized):
        if authorized is not None and not authorized():
            return True
        if rack_review is not None:
            return self._rack_review_blocked(rack_review)
        return ((self.mutation_fence is not None and self.mutation_fence() is not None)
                or self._a1_project_model() != a1_model)

    def _not_sent(self, job_id, event):
        stage = event.get("stage") if event.get("stage") in NOT_SENT_STAGES else None
        code = _code(event.get("code"), "not_sent")
        with self.lock:
            row = self._row(job_id)
            if row is None or row["state"] == VOIDED:
                return
            self._note_file(job_id, event)
            if row["state"] == "uploading":
                self._transition(job_id, "failed", error=code, stage=stage,
                                 event={"event": "not_sent", "stage": stage, "code": code}, only_from="uploading")
            elif row["state"] == "sending" and stage == "command":
                self._transition(job_id, "failed", error=code, stage=stage,
                                 event={"event": "not_sent", "stage": stage, "code": code}, only_from="sending")
            elif row["state"] == "sending":
                # Inconsistent with an issued go: unknown, never "not sent".
                self._transition(job_id, "uncertain", error="helper_protocol_error",
                                 event={"event": "not_sent", "stage": stage, "code": code}, only_from="sending")
            else:
                self._append(job_id, {"event": "not_sent", "stage": stage, "code": code})

    def _result(self, job_id, event):
        outcome = event.get("outcome") if event.get("outcome") in RESULT_OUTCOMES else "unknown"
        err_code = event.get("err_code") if type(event.get("err_code")) is int and -2**31 <= event["err_code"] < 2**32 else None
        details = {"event": "result", "outcome": outcome, "err_code": err_code, "reason": _text(event.get("reason"))}
        with self.lock:
            row = self._row(job_id)
            if row is None or row["state"] == VOIDED:
                return
            if row["state"] == "sending":
                if outcome == "sent" and err_code in (0, None):
                    if self._transition(job_id, "sent", stage="watch", event=details, only_from="sending"):
                        self._deadline(job_id, "sent", WATCH_DEADLINE_SECONDS)
                elif outcome == "refused":
                    self._transition(job_id, "failed", error="printer_refused", err_code=err_code, event=details,
                                     only_from="sending")
                else:
                    self._transition(job_id, "uncertain", error="printer_reply_unknown", err_code=err_code,
                                     event=details, only_from="sending")
            elif row["state"] == "uploading":
                # A publish result without a go token: the helper cannot be trusted.
                self._transition(job_id, "uncertain", error="helper_protocol_error", err_code=err_code,
                                 event=details, only_from="uploading")
            else:
                self._append(job_id, details)

    def _watch(self, job_id, event):
        value = event.get("state")
        if value not in WATCH_STATES:
            return
        with self.lock:
            row = self._row(job_id)
            if row is None or row["state"] != "sent":
                return
            if value == "preparing":
                if row["stage"] != "preparing":
                    self.db.execute("UPDATE lan_print_jobs SET stage='preparing', updated_at=? WHERE job_id=?",
                                    (self.wall(), job_id))
                    self._append(job_id, {"event": "watch", "stage": "preparing"})
            else:
                self._transition(job_id, value, stage="watch", event={"event": "watch"}, only_from="sent")

    def helper_stopped(self, generation=None):
        """The helper process ended: no job of it can get a go any more."""
        with self.lock:
            self._settle_in_flight("helper_stopped")
            waiters = list(self.mapping_waiters.values())
        for waiter in waiters:
            waiter["error"] = "printer_link_unavailable"
            waiter["done"].set()

    # ----- hotend mapping query (read-only) -----------------------------------------------
    def _mapping_waiter(self, event):
        request_id = event.get("request_id")
        if type(request_id) is not str:
            return None
        with self.lock:
            return self.mapping_waiters.get(request_id)

    def _mapping_reply(self, event):
        waiter = self._mapping_waiter(event)
        if waiter is None or waiter["done"].is_set():
            return
        reply = event.get("reply")
        if type(reply) is dict:
            waiter["reply"] = reply
        else:
            waiter["error"] = "mapping_failed"
        waiter["done"].set()

    def _mapping_error(self, event):
        """The helper could not answer this query: end the wait now with its
        (sanitized) code instead of letting it run into mapping_timeout."""
        waiter = self._mapping_waiter(event)
        if waiter is None or waiter["done"].is_set():
            return
        waiter["error"] = _code(event.get("code"), "mapping_failed")
        waiter["done"].set()

    @staticmethod
    def _mapping_body(body):
        """The body exactly as the helper accepts it, or invalid_request:
        non-empty, allowed keys only, at most 32 KiB as the helper encodes it
        (Foundation writes "/" as "\\/" and non-ASCII as UTF-8)."""
        if type(body) is not dict or not body or not set(body) <= MAPPING_BODY_KEYS:
            raise _invalid()
        try:
            text = json.dumps(body, separators=(",", ":"), ensure_ascii=False, allow_nan=False)
            size = len(text.encode("utf-8")) + text.count("/")
        except (ValueError, TypeError, RecursionError, UnicodeError):
            raise _invalid() from None
        if size > MAPPING_BODY_BYTES - MAPPING_BODY_MARGIN:
            raise _invalid()
        return body

    def nozzle_mapping(self, raw, timeout=MAPPING_TIMEOUT_SECONDS):
        if type(raw) is not dict or set(raw) != {"request_id", "body"}:
            raise _invalid()
        body = self._mapping_body(raw["body"])
        request_id = _uuid(raw["request_id"])
        command = {"cmd": "nozzle_mapping", "request_id": request_id, "body": body}
        # The line as printer_link writes it must fit the helper's line limit,
        # or the helper would drop it without an answer.
        if len(json.dumps(command, separators=(",", ":"), allow_nan=False).encode()) >= HELPER_LINE_BYTES:
            raise _invalid()
        if not self.enabled:
            raise LanPrintError("lan_print_disabled")
        helper = self.link.helper_state()
        if helper == "credential_unavailable":
            raise LanPrintError("credential_unavailable")
        generation = self.link.ready_generation()
        if helper != "ready" or generation is None:
            raise LanPrintError("printer_link_unavailable")
        with self.lock:
            now = self.clock()
            if self.last_mapping_query is not None and now - self.last_mapping_query < MAPPING_INTERVAL_SECONDS:
                raise LanPrintError("mapping_rate_limited", 429)
            self.last_mapping_query = now
            waiter = {"done": threading.Event(), "reply": None, "error": None}
            self.mapping_waiters[request_id] = waiter
        try:
            if not self.link.send(command, generation=generation):
                raise LanPrintError("printer_link_unavailable")
            if not waiter["done"].wait(timeout):
                raise LanPrintError("mapping_timeout", 504)
            error = waiter["error"]
            if error == "invalid_mapping_query":
                raise _invalid()
            if error:
                raise LanPrintError(error, MAPPING_ERROR_STATUS.get(error, 502))
            return {"request_id": request_id, "reply": waiter["reply"]}
        finally:
            with self.lock:
                self.mapping_waiters.pop(request_id, None)
