"""Durable, fail-closed controller ledger and private immutable artifact store."""
from contextlib import contextmanager
from dataclasses import replace
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import sqlite3
import stat
import threading
import time
import uuid

if os.name != "nt":
    import fcntl

from controller.companion_identity import identity as companion_identity

from .archive import ArchiveRejected, CHUNK, MAX_ARTIFACT, validate_archive
from .lan_print import RACK_MODELS, H2CProductIdentity
from .storage import DEFAULT_STORAGE_BUDGET, DEFAULT_FREE_SPACE_RESERVE, StorageBudget, StorageError
from . import paired_confirmation
from . import print_review, print_dispatch, dispatch_authorization

KINDS = ("refresh_status", "jog", "home", "ams_dry_start", "ams_dry_stop", "prepare_print", "print", "set_chamber_light")
# A fresh idle report cannot resolve an earlier possibly delivered start. The
# persisted printer-scoped uncertainty fences another start until an explicit
# correlated resolution contract exists. Read-only work and stop stay separate.
PHYSICAL_START_KINDS = ("print", "home", "jog", "ams_dry_start")
STATES = ("idle", "preparing", "printing", "paused", "finished", "failed", "unknown")
PREPARATION_EVIDENCE = ("package_opened", "print_review_observed")
EVIDENCE = ("status_observed", "ui_action_confirmed", "printer_acceptance_confirmed", "printer_execution_observed", "print_dispatch_observed", "chamber_light_observed", "motion_requested", *PREPARATION_EVIDENCE)
EVIDENCE_FOR_KIND = {kind: ("ui_action_confirmed", "printer_acceptance_confirmed", "printer_execution_observed") for kind in KINDS}
EVIDENCE_FOR_KIND.update(refresh_status=("status_observed",), prepare_print=PREPARATION_EVIDENCE,
                         set_chamber_light=("chamber_light_observed",),
                         print=("printer_acceptance_confirmed", "printer_execution_observed", "print_dispatch_observed"))
for _motion_kind in ("jog", "home"):
    EVIDENCE_FOR_KIND[_motion_kind] += ("motion_requested",)
MAX_JSON = 64 << 10
MAX_STORAGE = DEFAULT_STORAGE_BUDGET
QUEUE_TTL = 300
WORKER_FRESHNESS = 15
CLAIM_TTL = 120


class MobileConnections:
    """Process-local presence of authenticated readers. Never grants printer authority."""
    expires_after = 30

    def __init__(self, clock, confirm_device=None):
        self.clock = clock
        self.confirm_device = confirm_device
        self.confirmed = set()
        self.lock = threading.Lock()
        self.last_seen = {'ipad': None, 'iphone': None}
        self.tunnels = {}
        self.observed_tunnels = set()

    @staticmethod
    def valid_device(device, session):
        if device not in ('ipad', 'iphone') or not isinstance(session, str) or len(session) != 36:
            return False
        try:
            parsed = uuid.UUID(session)
        except ValueError:
            return False
        return str(parsed) == session and parsed.version == 4

    def _remember(self, device):
        # The scoped owner store acknowledges the first authenticated contact.
        # A storage failure leaves liveness usable and the next contact can retry.
        if self.confirm_device is None:
            return False
        if device not in self.confirmed:
            try:
                self.confirm_device(device)
            except (OSError, ValueError):
                return False
            self.confirmed.add(device)
        return True

    def observe(self, device, session):
        if self.valid_device(device, session):
            with self.lock:
                self.last_seen[device] = self.clock()
                return self._remember(device)
        return False

    def open_tunnel(self, device, session):
        if not self.valid_device(device, session):
            return None
        with self.lock:
            if len(self.tunnels) >= 32:
                return None
            handle = object()
            self.tunnels[handle] = (device, None)
            return handle

    def flowing(self, handle):
        with self.lock:
            if handle in self.tunnels:
                device, _ = self.tunnels[handle]
                self.tunnels[handle] = (device, self.clock())
                self.observed_tunnels.add(device)
                self._remember(device)

    def close_tunnel(self, handle):
        with self.lock:
            self.tunnels.pop(handle, None)

    def snapshot(self):
        with self.lock:
            now = self.clock()
            result = {'schema_version': 1, 'expires_after_seconds': self.expires_after}
            for device, last in self.last_seen.items():
                times = [t for cls, t in self.tunnels.values() if cls == device and t is not None]
                if last is not None:
                    times.append(last)
                if any(0 <= now - value < self.expires_after for value in times):
                    state = 'connected'
                elif last is not None or device in self.observed_tunnels:
                    state = 'not_connected'
                else:
                    state = 'unreported'
                result[device] = {'state': state}
            return result


class ControllerError(Exception):
    def __init__(self, code, status=400):
        self.code, self.status = code, status
        super().__init__(code)


def utc(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def timestamp(value):
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            raise ValueError()
        return parsed.timestamp()
    except (ValueError, TypeError, AttributeError, OverflowError):
        raise ControllerError("invalid_timestamp") from None


def identity(value):
    if not isinstance(value, str) or re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", value) is None:
        raise ControllerError("invalid_id")
    return str(uuid.UUID(value))


def sha(value):
    if not isinstance(value, str) or re.fullmatch(r"[0-9a-f]{64}", value) is None:
        raise ControllerError("invalid_sha256")
    return value


def _pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ControllerError("duplicate_json_key")
        result[key] = value
    return result


def _number(text, kind):
    if len(text) > 128:
        raise ControllerError("numeric_limit")
    value = kind(text)
    if type(value) is float and not math.isfinite(value):
        raise ControllerError("invalid_number")
    return value


def parse_json(raw):
    if len(raw) > MAX_JSON:
        raise ControllerError("body_too_large", 413)
    try:
        value = json.loads(raw.decode("utf-8"), object_pairs_hook=_pairs,
                           parse_int=lambda x: _number(x, int), parse_float=lambda x: _number(x, float),
                           parse_constant=lambda _: (_ for _ in ()).throw(ControllerError("invalid_number")))
        if not isinstance(value, dict):
            raise ValueError()
        return value
    except (UnicodeError, ValueError, RecursionError):
        raise ControllerError("invalid_json") from None


def private_directory(path):
    path = Path(path).absolute()
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ControllerError("private_directory_required")
    return path


def create_config(path):
    path = Path(path)
    private_directory(path.parent)
    config = {"api_version": 1, "controller_id": str(uuid.uuid4()), "bearer_token": secrets.token_urlsafe(32)}
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "wb") as output:
        output.write(json.dumps(config).encode())
        output.flush()
        os.fsync(output.fileno())
    return config


def load_config(path):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(source.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or
                stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 4096):
            raise ControllerError("private_config_required")
        config = parse_json(source.read(4097))
    identity(config.get("controller_id"))
    token = config.get("bearer_token")
    if config.get("api_version") != 1 or not isinstance(token, str) or re.fullmatch(r"[A-Za-z0-9_-]{43}", token) is None:
        raise ControllerError("invalid_config")
    return config


def parameters(kind, values):
    if not isinstance(values, dict):
        raise ControllerError("invalid_parameters")
    expected = {"refresh_status": set(), "jog": {"axis", "distance_mm"}, "home": {"axes"},
                "ams_dry_start": {"ams_id", "temperature_c", "duration_minutes"},
                "ams_dry_stop": {"ams_id"}, "prepare_print": {"plate_index", "artifact_sha256", "artifact_byte_count"},
                "print": {"plate_index", "artifact_sha256", "artifact_byte_count", "project_revision"},
                "set_chamber_light": {"on"}}[kind]
    if set(values) != expected:
        raise ControllerError("invalid_parameters")
    if kind == "set_chamber_light" and type(values["on"]) is not bool:
        raise ControllerError("invalid_parameters")
    if kind == "jog" and (values["axis"] not in ("x", "y", "z") or
                          type(values["distance_mm"]) not in (int, float) or values["distance_mm"] not in (-10, -1, 1, 10)):
        raise ControllerError("invalid_parameters")
    if kind == "home" and values["axes"] != ["x", "y", "z"]:
        raise ControllerError("invalid_parameters")
    if kind.startswith("ams_dry"):
        if not isinstance(values["ams_id"], str) or re.fullmatch(r"[A-Za-z0-9_-]{1,64}", values["ams_id"]) is None:
            raise ControllerError("invalid_parameters")
    if kind == "ams_dry_start" and (type(values["temperature_c"]) is not int or not 40 <= values["temperature_c"] <= 70 or
                                    type(values["duration_minutes"]) is not int or not 30 <= values["duration_minutes"] <= 1440):
        raise ControllerError("invalid_parameters")
    if kind in ("prepare_print", "print"):
        sha(values["artifact_sha256"])
        if (type(values["plate_index"]) is not int or not 1 <= values["plate_index"] <= 64 or
                type(values["artifact_byte_count"]) is not int or not 1 <= values["artifact_byte_count"] <= MAX_ARTIFACT):
            raise ControllerError("invalid_parameters")
    if kind == "print" and (type(values["project_revision"]) is not int or not 0 <= values["project_revision"] < 2**63):
        raise ControllerError("invalid_parameters")


# Where a published printer identity may come from: Bambu Connect's own window
# (three readings), or the companion's authenticated report stream to the
# printer. Anything else is refused.
PRINTER_IDENTITY_SOURCES = ("connect_selected_device_ui", "connect_about_ui", "connect_print_review_ui", "lan_authenticated_mqtt")


class ControllerService:
    printer_authorized = printer_parent = None
    @staticmethod
    def _state_resources(directory, stage_root, storage_budget_bytes, free_space_reserve_bytes):
        root = private_directory(directory)
        from .model_restrictions import ModelRestrictions
        artifacts = private_directory(root / "artifacts")
        try:
            storage = StorageBudget(artifacts.resolve(strict=True), stage_root,
                                         storage_budget_bytes=storage_budget_bytes,
                                         free_space_reserve_bytes=free_space_reserve_bytes)
        except StorageError as error:
            raise ControllerError(error.code, error.status) from None
        return root, artifacts, ModelRestrictions(root), storage

    @staticmethod
    def _lock_database(root):
        lock_fd = os.open(root / ".controller.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(lock_fd)
            raise ControllerError("controller_already_running", 409) from None
        try:
            database = root / "jobs.sqlite3"
            if not database.exists():
                fd = os.open(database, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
                os.close(fd)
            info = database.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600:
                raise ControllerError("private_database_required")
        except BaseException:
            os.close(lock_fd)
            raise
        return database, lock_fd

    def __init__(self, directory, controller_id, *, clock=time.monotonic, wall=time.time, stage_root=None,
                 storage_budget_bytes=MAX_STORAGE, free_space_reserve_bytes=DEFAULT_FREE_SPACE_RESERVE,
                 paired_client_id=None, motion_controls=None, printer_parent=None):
        self.root, self.artifacts, self.model_restrictions, self.storage = self._state_resources(
            directory, stage_root, storage_budget_bytes, free_space_reserve_bytes
        )
        self.printer_parent, self.printer_authorized = printer_parent, None
        if printer_parent is not None:
            # Reuse the authenticated controller's budget, immutable uploads
            # and persistent serial restrictions. Only job state is separate.
            self.model_restrictions.close()
            self.model_restrictions = printer_parent.model_restrictions
            self.storage, self.artifacts = printer_parent.storage, printer_parent.artifacts
        self.controller_id = identity(controller_id)
        self.bambu_bridge = None  # optional status source (bambu_bridge.BambuBridge)
        self.bridge_print = None  # optional print-job ledger (bridge_print.BridgePrintJobs)
        self.lan_print = None  # optional LAN print ledger (lan_print.LanPrintJobs); status key only, never a capability
        self.printer_storage = None  # explicit file-operation ledger; never an actuation capability
        self.artifact_transfers = None  # lazy bounded byte admission; no printer operation
        self.paired_client_id = identity(paired_client_id) if paired_client_id is not None else None
        self.supervised_print = None
        self.supervised_deadlines = {}
        self.supervised_authorizations = {}
        self.supervised_print_check = False
        self.supervised_dispatch_authorize = False
        self.paired_print_confirmation = False
        self.task_controls = None
        # Trusted local composition only. No HTTP caller supplies motion context
        # or turns this dependency on; None preserves the legacy fixture path.
        self.motion_controls = motion_controls
        self._issued_motion_reviews = {}
        # Read-only media provider, installed only by trusted local startup.
        # It has no worker command or print-authority access.
        self.camera = None
        # Optional read-only notification outbox; only trusted startup installs it.
        self.print_notifications = None
        self.dispatch_authorizations = {}
        self.dispatch_deadlines = {}
        self.guarded_dispatch_validator = None
        self._prepared_review_origins = {}
        self.session_id = printer_parent.session_id if printer_parent is not None else str(uuid.uuid4())
        self.clock, self.wall = clock, wall
        self.mobile_connections = MobileConnections(clock)
        self.lock = threading.RLock()
        self.upload_lock = threading.Lock()
        self.worker = None
        self.chamber_light = None
        self.deadlines = {}
        self.claims = {}
        self.preparation_worker = None
        self.preparation_printer = None
        self.reconcile_pending = None
        self.reconcile_claim = None
        self.device_recovery_in_progress = False
        self.print_review_context = None
        # Preparation envelopes are not retained by the API v1 job schema.
        # Only a new submit in this process can establish current-session origin.
        self._preparation_origins = {}
        self.review_deadlines = {}
        database, self.lock_fd = self._lock_database(self.root)
        self.db = sqlite3.connect(database, check_same_thread=False, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=FULL")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS artifacts(id TEXT PRIMARY KEY, sha TEXT NOT NULL, bytes INTEGER NOT NULL,
                path TEXT UNIQUE NOT NULL, plates TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS jobs(id TEXT PRIMARY KEY, body_sha TEXT NOT NULL, kind TEXT NOT NULL,
                printer TEXT NOT NULL, parameters TEXT NOT NULL, artifact TEXT, state TEXT NOT NULL,
                created REAL NOT NULL, expires REAL NOT NULL, updated REAL NOT NULL, result TEXT, error TEXT);
            CREATE INDEX IF NOT EXISTS jobs_printer_outcome ON jobs(printer,state,kind);
            CREATE TABLE IF NOT EXISTS job_chamber_light(job TEXT PRIMARY KEY, binding TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS job_motion_bindings(job TEXT PRIMARY KEY, binding TEXT NOT NULL,
                parameters BLOB NOT NULL, context BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS job_motion_worker_outcomes(job TEXT PRIMARY KEY, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS job_motion_resolutions(job TEXT PRIMARY KEY, body TEXT NOT NULL);
            CREATE TRIGGER IF NOT EXISTS motion_resolution_no_update BEFORE UPDATE ON job_motion_resolutions
                BEGIN SELECT RAISE(ABORT, 'motion_resolution_immutable'); END;
            CREATE TRIGGER IF NOT EXISTS motion_resolution_no_delete BEFORE DELETE ON job_motion_resolutions
                BEGIN SELECT RAISE(ABORT, 'motion_resolution_immutable'); END;
            CREATE TABLE IF NOT EXISTS job_motion_acknowledgments(job TEXT PRIMARY KEY, acknowledgment TEXT UNIQUE NOT NULL,
                request_sha TEXT NOT NULL, body TEXT NOT NULL);
            CREATE TRIGGER IF NOT EXISTS motion_acknowledgment_no_update BEFORE UPDATE ON job_motion_acknowledgments
                BEGIN SELECT RAISE(ABORT, 'motion_acknowledgment_immutable'); END;
            CREATE TRIGGER IF NOT EXISTS motion_acknowledgment_no_delete BEFORE DELETE ON job_motion_acknowledgments
                BEGIN SELECT RAISE(ABORT, 'motion_acknowledgment_immutable'); END;
            CREATE TABLE IF NOT EXISTS job_chamber_light_acknowledgments(job TEXT PRIMARY KEY, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS print_reviews(id TEXT PRIMARY KEY, sha TEXT NOT NULL, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS job_print_reviews(job TEXT PRIMARY KEY, review TEXT UNIQUE NOT NULL,
                sha TEXT NOT NULL, consumed REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS job_supervised_print(job TEXT PRIMARY KEY, readiness TEXT UNIQUE NOT NULL, binding TEXT NOT NULL, dispatched REAL);
        """)
        self.db.execute("CREATE TABLE IF NOT EXISTS paired_print_confirmations(id TEXT PRIMARY KEY, review TEXT UNIQUE NOT NULL, request TEXT UNIQUE NOT NULL, fingerprint TEXT NOT NULL, authorization TEXT NOT NULL)")
        from .print_tracking import PrintTracking
        self.print_tracking = PrintTracking(self)
        self._recover_startup_jobs()

    def _recover_startup_jobs(self):
        """An unclaimed guarded queue row can prove no dispatch, never a UI outcome."""
        with self.transaction():
            recorded = self.wall()
            self.db.execute("UPDATE jobs SET state='uncertain',error='controller_restarted',updated=? WHERE state IN ('awaiting_execution','running')", (recorded,))
            for row in self.db.execute("SELECT * FROM jobs WHERE kind='print' AND state='accepted'").fetchall():
                proof = self._accepted_guarded_no_dispatch_proof(row, recorded)
                if proof is None:
                    # Missing/inconsistent/legacy Print records cannot become a
                    # definitive refusal merely because the controller restarted.
                    self.db.execute("UPDATE jobs SET state='uncertain',error='controller_restarted',updated=? WHERE id=?", (recorded, row["id"]))
                else:
                    self.db.execute("UPDATE jobs SET state='failed',result=?,error='controller_restarted_before_execution',updated=? WHERE id=?",
                                    (print_review.canonical(proof).decode("utf-8"), recorded, row["id"]))
            self.db.execute("UPDATE jobs SET state='failed',error='controller_restarted_before_execution',updated=? WHERE state='accepted' AND kind!='print'", (recorded,))

    def _accepted_guarded_no_dispatch_proof(self, row, recorded, reason="controller_restarted_before_execution"):
        """Validate historical durable bindings; no current capability or grant is minted."""
        try:
            if reason not in ("controller_restarted_before_execution", "queue_expired"):
                return None
            if row["kind"] != "print" or row["state"] != "accepted" or row["result"] is not None or row["error"] is not None:
                return None
            if not math.isfinite(recorded) or recorded < row["created"]:
                # Preserve the actual clock. Do not persist an unusable terminal
                # proof or manufacture a later restart timestamp on rollback.
                return None
            held = self.db.execute("SELECT * FROM job_supervised_print WHERE job=?", (row["id"],)).fetchone()
            consumed = self.db.execute("SELECT * FROM job_print_reviews WHERE job=?", (row["id"],)).fetchone()
            if not held or not consumed or held["dispatched"] is not None or consumed["consumed"] != row["created"]:
                return None
            binding = parse_json(held["binding"].encode("utf-8"))
            print_review.exact(binding, {"mode", "dispatch_authorization", "authorization", "review", "worker_id", "process", "execution_authorization"})
            if binding["mode"] != dispatch_authorization.MODE or binding["execution_authorization"] is not None:
                return None
            auth = binding["dispatch_authorization"]
            dispatch_authorization.validate_authorization(auth)
            if auth["schema_version"] == 2 and auth["intended_request_id"] != row["id"]:
                return None
            for key in ("authorization_id", "readiness_id", "client_instance_id", "controller_id", "session_id", "stage_request_id"):
                print_review.identifier(auth[key])
            print_review.text(auth["printer_id"])
            print_dispatch.reference(auth["print_review"])
            owner = dispatch_authorization.owner_authorization(binding["authorization"])
            if owner["schema_version"] != auth["schema_version"] or (auth["schema_version"] == 2 and
                    owner["intended_request_id"] != auth["intended_request_id"]): return None
            if auth["schema_version"] == 2:
                receipt = self.db.execute("SELECT authorization FROM paired_print_confirmations WHERE id=? AND request=?",
                                          (auth["readiness_id"],row["id"])).fetchone()
                if not receipt or receipt["authorization"] != print_review.canonical(auth).decode(): return None
            if (auth["controller_id"] != self.controller_id or held["readiness"] != auth["readiness_id"] or
                    any(print_review.canonical(owner[k]) != print_review.canonical(auth[k]) for k in
                        ("readiness_id", "client_instance_id", "controller_id", "session_id", "printer_id", "stage_request_id", "print_review")) or
                    auth["owner_expires_at"] != owner["expires_at"]):
                return None
            print_review.text(binding["worker_id"])
            process = binding["process"]
            if (not isinstance(process, list) or len(process) != 2 or type(process[0]) is not int or not 0 < process[0] < 2**31 or
                    type(process[1]) not in (int, float) or not math.isfinite(process[1]) or process[1] <= 0):
                return None
            reference = auth["print_review"]
            if (consumed["review"], consumed["sha"]) != (reference["review_id"], reference["review_sha256"]):
                return None
            review = self._load_print_review(reference["review_id"])
            if print_review.canonical(binding["review"]) != print_review.canonical(review):
                return None
            print_review.exact(review, {"schema_version", "review_id", "review_sha256", "controller_id", "session_id", "paired_client_id",
                                      "created_at", "expires_at", "adapter", "target", "artifact", "mapping", "options", "observation", "blockers"})
            if (type(review["schema_version"]) is not int or review["schema_version"] != 1 or
                    review["controller_id"] != auth["controller_id"] or review["session_id"] != auth["session_id"] or
                    review["paired_client_id"] not in (None, auth["client_instance_id"]) or
                    auth["review_expires_at"] != review["expires_at"] or auth["printer_id"] != row["printer"] or
                    review["target"]["printer_id"] != row["printer"] or
                    print_review.canonical(auth["artifact"]) != print_review.canonical(review["artifact"])):
                return None
            context = {"schema_version": 1, **{k: review[k] for k in ("adapter", "target", "artifact", "mapping", "options", "observation", "blockers")}}
            if print_review.canonical(print_review.validate_context(context)) != print_review.canonical(context):
                return None
            print_dispatch.supported_snapshot(review)
            issued, admission = print_review.moment(auth["issued_at"]), print_review.moment(auth["admission_expires_at"])
            owner_end, review_end = print_review.moment(auth["owner_expires_at"]), print_review.moment(auth["review_expires_at"])
            if (not all(math.isfinite(v) for v in (issued, admission, owner_end, review_end, row["created"], recorded)) or
                    not issued < admission <= min(issued + dispatch_authorization.ADMISSION_TTL, owner_end, review_end) or
                    not issued - 5 <= row["created"] < admission):
                return None
            values = parse_json(row["parameters"].encode("utf-8"))
            parameters("print", values)
            artifact = review["artifact"]
            expected = {"artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"],
                        "plate_index": artifact["plate_index"], "project_revision": artifact["project_revision"]}
            if row["artifact"] != artifact["artifact_id"] or print_review.canonical(values) != print_review.canonical(expected):
                return None
            self._bound_artifact(row["artifact"], values)
            stage = self.db.execute("SELECT * FROM jobs WHERE id=?", (auth["stage_request_id"],)).fetchone()
            stage_values = {k: v for k, v in expected.items() if k != "project_revision"}
            if (not stage or stage["kind"] != "prepare_print" or stage["state"] != "succeeded" or stage["printer"] != row["printer"] or
                    stage["artifact"] != row["artifact"] or stage["result"] is None or
                    print_review.canonical(parse_json(stage["parameters"].encode("utf-8"))) != print_review.canonical(stage_values)):
                return None
            self._validate_bound_result(stage, parse_json(stage["result"].encode("utf-8")))
            return {"evidence": "server_dispatch_not_started", "details": {
                "schema_version": 1, "mode": dispatch_authorization.MODE, "source": "controller_durable_queue", "job_id": row["id"],
                **{k: auth[k] for k in ("controller_id", "session_id", "client_instance_id", "readiness_id", "printer_id", "stage_request_id", "print_review", "artifact")},
                "dispatch_authorization": {"schema_version": 1, "authorization_id": auth["authorization_id"]},
                "previous_state": "accepted", "dispatch_started": False, "reason": reason, "recorded_at": utc(recorded)}}
        except (ControllerError, print_review.ReviewInvalid, KeyError, TypeError, ValueError, OverflowError, IndexError):
            return None

    @contextmanager
    def transaction(self):
        with self.lock:
            self.db.execute("BEGIN IMMEDIATE")
            try:
                yield
                self.db.execute("COMMIT")
            except BaseException:
                self.db.execute("ROLLBACK")
                raise

    def transfers(self):
        with self.lock:
            if self.artifact_transfers is None:
                from .artifact_transfers import ArtifactTransfers
                self.artifact_transfers = ArtifactTransfers(self)
            return self.artifact_transfers

    def close(self):
        if self.printer_parent is None:
            self.model_restrictions.close()
        if self.artifact_transfers is not None:
            self.artifact_transfers.close()
        if self.motion_controls is not None:
            self.motion_controls.close()
        if self.camera is not None:
            self.camera.close()
        if self.print_notifications is not None:
            self.print_notifications.close()
        with self.lock:
            self.db.close()
            os.close(self.lock_fd)

    def _expire(self):
        now = self.clock()
        for job, deadline in list(self.deadlines.items()):
            if now >= deadline:
                row = self.db.execute("SELECT * FROM jobs WHERE id=? AND state='accepted'", (job,)).fetchone()
                if row is not None:
                    recorded = self.wall()
                    if row["kind"] == "print":
                        proof = self._accepted_guarded_no_dispatch_proof(row, recorded, "queue_expired")
                        # As at restart, only the intact unclaimed durable
                        # binding can become a definitive server refusal.
                        state = "failed" if proof is not None else "uncertain"
                        result = print_review.canonical(proof).decode("utf-8") if proof is not None else None
                        self.db.execute("UPDATE jobs SET state=?,result=?,error='queue_expired',updated=? WHERE id=? AND state='accepted'",
                                        (state, result, recorded, job))
                    else:
                        self.db.execute("UPDATE jobs SET state='failed',error='queue_expired',updated=? WHERE id=? AND state='accepted'", (recorded, job))
        for job, claim in list(self.claims.items()):
            if now >= claim[1]:
                self.db.execute("UPDATE jobs SET state='uncertain',error='worker_lease_expired',updated=? WHERE id=? AND state IN ('awaiting_execution','running')", (self.wall(), job))

    def _job(self, row):
        result = {"id": row["id"], "kind": row["kind"], "printer_id": row["printer"], "parameters": json.loads(row["parameters"]),
                "artifact_id": row["artifact"], "state": row["state"], "created_at": utc(row["created"]),
                "expires_at": utc(row["expires"]), "updated_at": utc(row["updated"]),
                "result": json.loads(row["result"]) if row["result"] else None,
                "error": {"code": row["error"]} if row["error"] else None}
        if row["kind"] == "print":
            ref = self.db.execute("SELECT review,sha FROM job_print_reviews WHERE job=?", (row["id"],)).fetchone()
            if ref:
                result["print_review"] = {"schema_version": 1, "review_id": ref["review"], "review_sha256": ref["sha"]}
            record = self.db.execute("SELECT binding FROM job_supervised_print WHERE job=?", (row["id"],)).fetchone()
            if record:
                try:
                    binding = parse_json(record["binding"].encode("utf-8"))
                    if binding.get("mode") == dispatch_authorization.MODE:
                        reference = {"schema_version": 1, "authorization_id": binding["dispatch_authorization"]["authorization_id"]}
                        dispatch_authorization.reference(reference)
                        result["mode"] = dispatch_authorization.MODE
                        result["dispatch_authorization"] = reference
                except (ControllerError, print_review.ReviewInvalid, KeyError, TypeError):
                    # Corrupt optional dispatch metadata cannot prevent GET of
                    # the unresolved job or supply a legacy fallback outcome.
                    pass
        if row["kind"] == "print":
            result.update(self.print_tracking.additions(row))
        if row["kind"] in ("home", "jog"):
            resolution = self._motion_resolution(row)
            if resolution is not None and resolution.get("kind") == "verified_no_input":
                result["motion_resolution"] = resolution
        if row["kind"] == "set_chamber_light":
            acknowledgment = self.db.execute("SELECT body FROM job_chamber_light_acknowledgments WHERE job=?", (row["id"],)).fetchone()
            if acknowledgment:
                result["lamp_acknowledgment"] = json.loads(acknowledgment["body"])
        return result

    def model_write_block(self, serial_sha256=None, *, rack_project=None, a1_project=False):
        """Fail closed on writes using only current authenticated report-stream evidence."""
        if self.printer_authorized is not None and not self.printer_authorized():
            return 'printer_identity_unavailable'
        with self.lock:
            worker = self.worker
            if not worker or not 0 <= self.clock() - worker['seen'] <= WORKER_FRESHNESS: return 'printer_identity_unavailable'
            printer = worker.get('printer')
            if not printer: return 'printer_identity_unavailable'
            try:
                identity = printer.get('identity') or {}
                selected = identity.get('serial_sha256')
                restrictions = getattr(self, 'model_restrictions', None)
                if restrictions is None: return 'printer_identity_unavailable'
                restricted = restrictions.restricted(selected)
                if rack_project is None and restricted: return 'printer_identity_unavailable'
                if rack_project is not None and getattr(restrictions, 'failed', True): return 'printer_identity_unavailable'
                if (identity.get('schema_version') != 1 or identity.get('source') not in ('connect_selected_device_ui', 'connect_about_ui', 'connect_print_review_ui', 'lan_authenticated_mqtt')
                    or type(selected) is not str or (serial_sha256 is not None and selected != serial_sha256)
                    or not -5 <= self.wall() - timestamp(printer['observed_at']) <= 30): return 'printer_identity_unavailable'
                native = getattr(self, '_native_model_sink', None)
                if ((rack_project is not None or a1_project) and native is not None
                        and native.firmware_blocks_print()):
                    return 'printer_identity_unavailable'
                if rack_project is not None:
                    if (identity.get('source') != 'lan_authenticated_mqtt' or native is None
                            or not native.has_current_full or native.printer is not printer
                            or native.rack_model_status() != rack_project):
                        return 'printer_identity_unavailable'
                    return None
                if native is not None:
                    if not native.has_current_full or native.printer is None or native.printer is not printer: return 'printer_identity_unavailable'
                    if (a1_project is True and serial_sha256 == selected and native.expected_sha == selected and
                            identity.get('source') == 'lan_authenticated_mqtt' and native.a1_project_requires_version_proof()):
                        return None if native.a1_version_model_status() is not None else 'printer_identity_unavailable'
                    subscription, evidence = native.model_status()
                elif self.motion_controls is not None and callable(getattr(self.motion_controls, 'model_admission_status', None)):
                    subscription, evidence, current_full = self.motion_controls.model_admission_status()
                    if not current_full: return 'printer_identity_unavailable'
                else: return 'printer_identity_unavailable'
                if (type(subscription) is not dict or subscription.get('printer_serial_sha256') != selected
                    or type(subscription.get('unqualified_observed')) is not bool or subscription['unqualified_observed']
                    or type(evidence) is not dict or evidence.get('printer_serial_sha256') != selected
                    or evidence.get('session_id') != subscription.get('session_id')): return 'printer_identity_unavailable'
                code, product = evidence.get('printer_type'), evidence.get('product_name')
                if code in RACK_MODELS or product in RACK_MODELS.values(): return 'printer_topology_unsupported'
                if code: return None if code in frozenset({'N6-V2', 'O1C2-V2', 'N6', 'N7', 'O1S-V2', 'O1E-V2', 'O1C', 'N9', 'O1E', 'O1S', 'O1D-V2', 'C12', 'N2S', 'N1', 'O1C2', 'C13', 'BL-P002', 'N7-V2', 'O1D', 'C11', 'BL-P001'}) else 'printer_identity_unavailable'
                return None if product in frozenset({'Bambu Lab A1', 'Bambu Lab X1E', 'Bambu Lab A1 mini', 'Bambu Lab X1', 'Bambu Lab P1P', 'Bambu Lab H2D Pro', 'Bambu Lab H2C', 'Bambu Lab A2L', 'Bambu Lab X2D', 'Bambu Lab X1 Carbon', 'Bambu Lab P1S', 'Bambu Lab P2S', 'Bambu Lab H2S', 'Bambu Lab H2D'}) else 'printer_identity_unavailable'
            except (AttributeError, KeyError, TypeError, ValueError, OverflowError): return 'printer_identity_unavailable'

    def lan_rack_printer_model(self, serial_sha256):
        """This proof applies only to a reviewed rack project send."""
        if serial_sha256 is None:
            return None
        return next((model for model in ("Bambu Lab H3C", "Bambu Lab P3C")
                     if self.model_write_block(serial_sha256, rack_project=model) is None), None)

    def lan_feed_identity(self, serial_sha256):
        """A review never survives replacement of the live monitor subscription."""
        with self.lock:
            if self.model_write_block(serial_sha256, a1_project=True) is not None:
                return None
            sink = getattr(self, "_native_model_sink", None)
            if sink is None or sink.expected_sha != serial_sha256 or not sink.has_current_full:
                return None
            subscription, evidence = sink.model_status()
            if subscription is None:
                return None
            if sink.h2c_requires_product_review():
                return H2CProductIdentity(subscription["session_id"], sink.h2c_product_eligible())
            model = sink.a1_version_model_status() or (evidence or {}).get("printer_type")
            return subscription.get("session_id"), model

    def lan_a1_version_printer_type(self, serial_sha256):
        with self.lock:
            if self.model_write_block(serial_sha256, a1_project=True) is None:
                sink = getattr(self, '_native_model_sink', None)
                if sink is not None and sink.expected_sha == serial_sha256:
                    return sink.a1_version_model_status()
        return None

    def health(self):
        return {"api_version": 1, "controller_id": self.controller_id, "session_id": self.session_id, "ok": True, "companion_build": companion_identity()}

    def status(self):
        # Read before the controller lock: the LAN ledger never takes this
        # service's lock while holding its own, and this never nests them.
        lan_print = self.lan_print.status() if self.lan_print is not None else None
        printer_storage = self.printer_storage.status() if self.printer_storage is not None else None
        if lan_print is not None:
            lan_print = {**lan_print, "admission_blocker": self.lan_print_admission_blocker(lan_print.get("printer_serial_sha256"))}
        with self.transaction():
            self._expire()
            age = max(0, self.clock() - self.worker["seen"]) if self.worker else None
            fresh = age is not None and age <= WORKER_FRESHNESS
            printer = self.worker["printer"] if self.worker else None
            observed = printer is not None and -5 <= self.wall() - timestamp(printer["observed_at"]) <= 30
            capabilities = {k: bool(fresh and observed and self.worker["capabilities"].get(k)) for k in KINDS}
            # Feature availability only; this cannot admit a physical command.
            capabilities["supervised_print_check"] = self.supervised_print_check
            capabilities["supervised_dispatch_authorize"] = self.supervised_dispatch_authorize
            capabilities["paired_print_confirmation"] = self.paired_print_confirmation
            capabilities["camera"] = self.camera is not None
            capabilities["camera_h264_live"] = bool(self.camera is not None and
                getattr(self.camera, "h264_live_available", False))
            capabilities["print_notifications"] = self.print_notifications is not None and self.print_notifications.provider is not None
            result = {**self.health(), "worker": {"connected": fresh, "heartbeat_age_seconds": age},
                    "capabilities": capabilities, "printer": printer}
            result["unresolved_print_ids"] = [row["id"] for row in self.db.execute(
                "SELECT * FROM jobs WHERE kind='print' AND state='uncertain' ORDER BY created").fetchall()
                if "print_resolution" not in self.print_tracking.additions(row)]
            lamp = self._fresh_chamber_light()
            result["chamber_light"] = lamp["snapshot"] if lamp else None
            result["task_control"] = self.task_controls.status() if self.task_controls is not None else None
            motion = self._motion_status()
            if motion is not None and not self._issue_motion_review(motion):
                motion = None
            result["motion_control"] = motion
            if self.motion_controls is not None and printer is not None and callable(getattr(self.motion_controls, "model_admission_status", None)):
                subscription, evidence, current_full = self.motion_controls.model_admission_status()
                selected = (printer.get("identity") or {}).get("serial_sha256")
                if (subscription is not None and current_full and
                    selected == subscription.get("printer_serial_sha256")):
                    result["printer_model_subscription"] = subscription
                    if evidence is not None: result["printer_model_evidence"] = evidence
            if self.bambu_bridge is not None:
                result["bambu_status"] = self.bambu_bridge.snapshot()
            if self.bridge_print is not None:
                result["bridge_print"] = self.bridge_print.capability()
            if lan_print is not None:
                # A top-level key beside bridge_print, deliberately not a
                # capabilities boolean (lifecycle health treats a new true
                # capability as a fault).
                result["lan_print"] = lan_print
            if printer_storage is not None:
                result["printer_storage"] = printer_storage
            if self.motion_controls is not None:
                for kind in ("home", "jog"):
                    try:
                        self._motion_ready(kind, printer["id"] if printer else None, motion)
                    except ControllerError:
                        capabilities[kind] = False
                    else:
                        capabilities[kind] = True
            result["observed_print"] = self.print_tracking.current_status(printer["id"]) if fresh and observed and printer else None
            capabilities["set_chamber_light"] = bool(lamp and lamp["qualified"])
            if self.supervised_print:
                try:
                    binding = self._supervised_ready(self.supervised_print["binding"]["gate"]["printer_id"])
                    gate = binding["gate"]
                    result["supervised_print"] = gate
                    result["capabilities"]["print"] = True
                    if printer is None:
                        result["printer"] = {"id":gate["printer_id"],"name":gate["printer_id"],"state":"unknown","observed_at":gate["observed_at"],"cloud_connected":None}
                except ControllerError: pass
            return result

    def startup_navigation_blocked(self):
        """No active command navigation; resolved history grants no actuation."""
        with self.transaction():
            rows = self.db.execute(
                "SELECT * FROM jobs WHERE kind IN (?,?,?,?) AND state IN ('accepted','awaiting_execution','running','uncertain')",
                PHYSICAL_START_KINDS).fetchall()
            return any(row["state"] != "uncertain" or
                       (self._motion_resolution(row) is None and
                        (row["kind"] != "print" or "print_resolution" not in self.print_tracking.additions(row)))
                       for row in rows)

    def worker_update(self, worker_id, capabilities, printer):
        # Internal trusted adapter only. No HTTP route can advertise capabilities.
        if not isinstance(worker_id, str) or not worker_id or not isinstance(capabilities, dict) or set(capabilities) - set(KINDS):
            raise ControllerError("invalid_worker")
        if any(type(v) is not bool for v in capabilities.values()):
            raise ControllerError("invalid_worker")
        if printer is not None:
            required = {"id", "name", "state", "observed_at", "cloud_connected"}
            if (not isinstance(printer, dict) or not required <= set(printer) or set(printer) - required - {"identity"} or
                    any(not isinstance(printer[k], str) or not 1 <= len(printer[k]) <= 256 for k in ("id", "name")) or
                    printer["state"] not in STATES or (printer["cloud_connected"] is not None and type(printer["cloud_connected"]) is not bool)):
                raise ControllerError("invalid_printer_snapshot")
            timestamp(printer["observed_at"])
            if "identity" in printer:
                proof = printer["identity"]
                if (not isinstance(proof, dict) or set(proof) != {"schema_version", "serial_sha256", "source"} or
                        type(proof["schema_version"]) is not int or proof["schema_version"] != 1 or
                        not isinstance(proof["serial_sha256"], str) or re.fullmatch(r"[0-9a-f]{64}", proof["serial_sha256"]) is None or
                        proof["source"] not in PRINTER_IDENTITY_SOURCES):
                    raise ControllerError("invalid_printer_snapshot")
        with self.transaction():
            self._expire()
            previous_printer = self.worker["printer"] if self.worker else None
            # The report stream naming its own printer after a gap is not a new
            # printer: retiring the stream for it would retire the evidence.
            link_resumed = (previous_printer is None and printer is not None and
                            (printer.get("identity") or {}).get("source") == "lan_authenticated_mqtt")
            changed = self.worker and (worker_id != self.worker["id"] or (not link_resumed and (
                      (previous_printer or {}).get("id") != (printer or {}).get("id") or
                      ((previous_printer or {}).get("identity") is not None and (printer or {}).get("identity") is not None and
                       previous_printer["identity"]["serial_sha256"] != printer["identity"]["serial_sha256"]))))
            if changed:
                if self.motion_controls is not None:
                    self.motion_controls.retire()
                self.chamber_light = None
                self.db.execute("UPDATE jobs SET state='uncertain',error='worker_context_changed',updated=? WHERE state IN ('awaiting_execution','running')", (self.wall(),))
                self.db.execute("UPDATE jobs SET state='failed',error='worker_context_changed',updated=? WHERE state='accepted'", (self.wall(),))
                self.claims.clear()
                self.print_review_context = None
            self.worker = {"id": worker_id, "seen": self.clock(), "capabilities": dict(capabilities),
                           "printer": json.loads(json.dumps(printer))}

    def configure_supervised_print(self, authorization, worker_id, process, enrolled_app_instance_id):
        """Owner-local, exact-review exception only; never generic hardware qualification."""
        try:
            auth = print_dispatch.authorization(authorization)
            enrolled = identity(enrolled_app_instance_id)
            if auth["client_instance_id"] != enrolled or auth["controller_id"] != self.controller_id or auth["session_id"] != self.session_id:
                raise print_review.ReviewInvalid()
            if type(process[0]) is not int or process[0] <= 0 or type(process[1]) not in (int, float) or not math.isfinite(process[1]) or process[1] <= 0:
                raise print_review.ReviewInvalid()
            with self.lock:
                snapshot = self._load_print_review(auth["print_review"]["review_id"])
                if snapshot["review_sha256"] != auth["print_review"]["review_sha256"] or snapshot["controller_id"] != self.controller_id or snapshot["session_id"] != self.session_id or snapshot["target"]["printer_id"] != auth["printer_id"]:
                    raise print_review.ReviewInvalid()
                if snapshot["paired_client_id"] not in (None,enrolled): raise print_review.ReviewInvalid()
                print_dispatch.supported_snapshot(snapshot)
                values = {"plate_index": snapshot["artifact"]["plate_index"], "artifact_sha256": snapshot["artifact"]["sha256"], "artifact_byte_count": snapshot["artifact"]["byte_count"], "project_revision": snapshot["artifact"]["project_revision"]}
                raw = print_review.canonical({"schema_version":1,"controller_id":self.controller_id,"session_id":self.session_id,"printer_id":auth["printer_id"],"artifact_id":snapshot["artifact"]["artifact_id"],"parameters":values})
                _, stage = self.resolved_preparation_for_review(raw, worker_id, trusted_printer_id=auth["printer_id"])
                if stage["id"] != auth["stage_request_id"]: raise print_review.ReviewInvalid()
                self.approved_print_review(raw, auth["print_review"], worker_id, process, stage,
                                           context=(self.print_review_context or {}).get("value"),
                                           allow_consumed=bool(self.supervised_print and self.supervised_print["binding"]["authorization"] == auth))
                captured = self.print_review_context
                if not captured or captured["worker_id"] != worker_id or not 0 <= self.clock()-captured["seen"] < print_review.OBSERVATION_TTL:
                    raise print_review.ReviewInvalid()
                observation = captured["value"]["observation"]
                observed = timestamp(observation["observed_at"])
                confirmed = timestamp(auth["confirmed_at"])
                expires = min(timestamp(auth["expires_at"]), timestamp(snapshot["expires_at"]), observed + print_review.OBSERVATION_TTL)
                if not -5 <= self.wall()-confirmed <= 120 or not -5 <= self.wall()-observed < print_review.OBSERVATION_TTL or self.wall() >= expires:
                    raise print_review.ReviewInvalid()
                gate = {"schema_version":1,"source":"owner_supervised_readiness","qualified":True,
                    "readiness_id":auth["readiness_id"],"client_instance_id":enrolled,"controller_id":self.controller_id,
                    "session_id":self.session_id,"printer_id":auth["printer_id"],"stage_request_id":stage["id"],
                    "print_review":auth["print_review"],"artifact":snapshot["artifact"],
                    "observed_at":observation["observed_at"],"expires_at":utc(expires)}
                value = {"gate":gate,"review":snapshot,"authorization":auth,"worker_id":worker_id,"process":[process[0],float(process[1])]}
                previous = self.supervised_print
                if previous and previous["binding"] == value: return
                # A readiness UUID is one owner authorization, not a renewable grant.
                # Only a fresh trusted equal-choice observation may replace its
                # unconsumed observation. The owner and snapshot deadlines are fixed.
                original = self.supervised_authorizations.get(auth["readiness_id"])
                immutable = {"authorization":auth,"worker_id":worker_id,"process":value["process"]}
                if original is not None and original != immutable: raise print_review.ReviewInvalid()
                if self.db.execute("SELECT 1 FROM job_supervised_print WHERE readiness=?",(auth["readiness_id"],)).fetchone():
                    raise print_review.ReviewInvalid()
                if previous and previous["binding"]["gate"]["readiness_id"] == gate["readiness_id"] and observed < timestamp(previous["binding"]["gate"]["observed_at"]):
                    raise print_review.ReviewInvalid()
                owner_deadline = self.supervised_deadlines.setdefault(auth["readiness_id"], self.clock()+timestamp(auth["expires_at"])-self.wall())
                deadline = min(owner_deadline, self.review_deadlines.get(snapshot["review_id"], float("-inf")),
                               captured["observation_deadline"], self.clock()+expires-self.wall())
                if self.clock() >= deadline: raise print_review.ReviewInvalid()
                self.supervised_authorizations[auth["readiness_id"]] = immutable
                self.supervised_print = {"binding":value,"deadline":deadline}
        except (print_review.ReviewInvalid, ControllerError, TypeError, KeyError, IndexError):
            self.supervised_print = None
            raise ControllerError("supervised_print_unqualified",409) from None

    def clear_supervised_print(self):
        with self.lock: self.supervised_print = None

    def _guarded_context(self, raw, reference, worker_id, process, stage, job_id=None):
        """Exact retained choices, with unknown/stale hardware left unknown."""
        if not self.supervised_dispatch_authorize:
            raise ControllerError("capability_unavailable", 409)
        if self.guarded_dispatch_validator is None:
            raise ControllerError("capability_unavailable", 409)
        self.guarded_dispatch_validator(worker_id, process, None)
        worker = self.worker
        body = self._print_review_intent(raw)
        if (not worker or worker["id"] != worker_id or not 0 <= self.clock()-worker["seen"] <= WORKER_FRESHNESS or
                (worker["printer"] is not None and worker["printer"]["id"] != body["printer_id"])):
            raise ControllerError("stale_printer_selection", 409)
        if (not stage or stage["kind"] != "prepare_print" or stage["state"] != "succeeded" or
                stage["printer_id"] != body["printer_id"] or stage["artifact_id"] != body["artifact_id"] or
                stage["parameters"] != {k:body["parameters"][k] for k in ("plate_index", "artifact_sha256", "artifact_byte_count")} or
                self._preparation_origins.get(stage["id"]) != (self.controller_id, self.session_id)):
            raise ControllerError("prepared_stage_unqualified", 409)
        if self.db.execute("SELECT 1 FROM jobs WHERE kind='prepare_print' AND printer=? AND state IN ('accepted','awaiting_execution','running','uncertain')",(body["printer_id"],)).fetchone():
            raise ControllerError("prepared_stage_unresolved", 409)
        context = self.print_review_context
        if context and context["worker_id"] != worker_id: raise ControllerError("approved_print_review_changed",409)
        review = self.approved_print_review(raw, reference, worker_id, process, stage,
            context=context["value"] if context else None, allow_consumed=job_id is not None)
        self.guarded_dispatch_validator(worker_id, process, None, review)
        consumed = self.db.execute("SELECT job FROM job_print_reviews WHERE review=?",(review["review_id"],)).fetchone()
        if consumed and consumed["job"] != job_id: raise ControllerError("print_review_consumed",409)
        if self.print_tracking.blocked(body["printer_id"], candidate_id=job_id, stage=stage, review_value=review):
            raise ControllerError("printer_action_unresolved",409)
        try: print_dispatch.supported_snapshot(review)
        except print_review.ReviewInvalid: raise ControllerError("supervised_print_unqualified",409) from None
        return review

    def issue_dispatch_authorization(self, raw, reference, client_id, worker_id, process, stage, owner_authorization):
        """Trusted fast callback only. It grants no machine observation or Send capability."""
        with self.lock:
            review = self._guarded_context(raw, reference, worker_id, process, stage)
            client = identity(client_id)
            self.guarded_dispatch_validator(worker_id, process, client, review)
            if review["paired_client_id"] not in (None,client): raise ControllerError("supervised_client_unenrolled",409)
            response = {"review":review,"dispatch_authorization":None,"authorization_blocker":"owner_supervised_readiness_unavailable"}
            if owner_authorization is None: return response
            try:
                owner = dispatch_authorization.owner_authorization(owner_authorization)
                paired = owner["schema_version"] == 2
                if paired and not self.paired_print_confirmation: return response
                expected = {"client_instance_id":client,"controller_id":self.controller_id,"session_id":self.session_id,
                    "printer_id":review["target"]["printer_id"],"stage_request_id":stage["id"],"print_review":reference}
                if any(owner[k] != v for k,v in expected.items()): return response
                now, mono = self.wall(), self.clock()
                if not -5 <= now-timestamp(owner["confirmed_at"]) <= 120 or now >= timestamp(owner["expires_at"]): return response
                immutable = {"authorization":owner,"worker_id":worker_id,"process":[process[0],float(process[1])]}
                original = self.supervised_authorizations.get(owner["readiness_id"])
                if original is not None and original != immutable: return response
                if self.db.execute("SELECT 1 FROM job_supervised_print WHERE readiness=?",(owner["readiness_id"],)).fetchone(): return response
                owner_deadline = self.supervised_deadlines.setdefault(owner["readiness_id"],mono+timestamp(owner["expires_at"])-now)
                expiry = min(now+dispatch_authorization.ADMISSION_TTL,timestamp(owner["expires_at"]),timestamp(review["expires_at"]),
                             now+owner_deadline-mono,now+self.review_deadlines[review["review_id"]]-mono)
                deadline = min(mono+expiry-now,owner_deadline,self.review_deadlines[review["review_id"]])
                if mono >= deadline: return response
                auth = {"schema_version":2 if paired else 1,"source":paired_confirmation.DISPATCH_SOURCE if paired else dispatch_authorization.SOURCE,"authorization_id":str(uuid.uuid4()),
                    "readiness_id":owner["readiness_id"],**{k:owner[k] for k in ("client_instance_id","controller_id","session_id","printer_id","stage_request_id","print_review")},
                    "artifact":review["artifact"],"issued_at":utc(now),"admission_expires_at":utc(expiry),
                    "owner_expires_at":owner["expires_at"],"review_expires_at":review["expires_at"]}
                if paired: auth["intended_request_id"] = owner["intended_request_id"]
                binding = {"mode":dispatch_authorization.MODE,"dispatch_authorization":auth,"authorization":owner,
                    "review":review,"worker_id":worker_id,"process":immutable["process"],"execution_authorization":None}
                self.supervised_authorizations[owner["readiness_id"]] = immutable
                self.dispatch_authorizations[auth["authorization_id"]] = json.loads(print_review.canonical(binding))
                self.dispatch_deadlines[auth["authorization_id"]] = deadline
                return json.loads(print_review.canonical({"review":review,"dispatch_authorization":auth,"authorization_blocker":None}))
            except (print_review.ReviewInvalid,TypeError,KeyError,IndexError): return response

    def issue_paired_print_confirmation(self, raw, reference, client_id, worker_id, process, stage, confirmation):
        """Durable one-tap receipt; a retry reads the same permission, never renews it."""
        if not self.paired_print_confirmation: raise ControllerError("capability_unavailable",409)
        try: consent = paired_confirmation.authorization(confirmation)
        except (print_review.ReviewInvalid, TypeError, KeyError):
            raise ControllerError("invalid_print_confirmation",400) from None
        with self.transaction():
            review = self._guarded_context(raw,reference,worker_id,process,stage)
            self.guarded_dispatch_validator(worker_id,process,client_id,review)
            expected = {"client_instance_id":client_id,"controller_id":self.controller_id,"session_id":self.session_id,
                        "printer_id":review["target"]["printer_id"],"stage_request_id":stage["id"],"print_review":reference}
            if any(consent[k] != value for k,value in expected.items()):
                raise ControllerError("print_confirmation_binding_mismatch",409)
            now = self.wall()
            # A confirmation must be created at the actual final Print tap.
            if not -5 <= now-timestamp(consent["confirmed_at"]) < paired_confirmation.TTL or now >= timestamp(consent["expires_at"]):
                raise ControllerError("print_confirmation_expired",409)
            fingerprint = hashlib.sha256(print_review.canonical({"intent":parse_json(raw),"confirmation":consent})).hexdigest()
            held = self.db.execute("SELECT * FROM paired_print_confirmations WHERE id=?",(consent["readiness_id"],)).fetchone()
            if held:
                if held["fingerprint"] != fingerprint: raise ControllerError("print_confirmation_changed",409)
                auth = parse_json(held["authorization"].encode())
                binding = self.dispatch_authorizations.get(auth["authorization_id"])
                if binding is None: raise ControllerError("print_confirmation_expired",409)
                self._guarded_ready(binding,admission=True,job_id=consent["intended_request_id"])
                return {"review":review,"dispatch_authorization":auth,"authorization_blocker":None}
            if self.db.execute("SELECT 1 FROM paired_print_confirmations WHERE review=? OR request=?",
                               (reference["review_id"],consent["intended_request_id"])).fetchone():
                raise ControllerError("print_confirmation_consumed",409)
            response = self.issue_dispatch_authorization(raw,reference,client_id,worker_id,process,stage,consent)
            auth = response["dispatch_authorization"]
            if auth is None: raise ControllerError("print_confirmation_expired",409)
            try:
                self.db.execute("INSERT INTO paired_print_confirmations VALUES(?,?,?,?,?)",(consent["readiness_id"],reference["review_id"],
                                consent["intended_request_id"],fingerprint,print_review.canonical(auth).decode()))
            except BaseException:
                self.dispatch_authorizations.pop(auth["authorization_id"],None)
                self.dispatch_deadlines.pop(auth["authorization_id"],None)
                raise
            return response

    def _guarded_ready(self, binding, *, admission=False, job_id=None):
        auth = binding["dispatch_authorization"]
        if auth["schema_version"] == 2 and (not self.paired_print_confirmation or auth["intended_request_id"] != job_id):
            raise ControllerError("print_confirmation_binding_mismatch",409)
        if auth["schema_version"] == 2:
            held = self.db.execute("SELECT authorization FROM paired_print_confirmations WHERE id=? AND request=?",
                                   (auth["readiness_id"],job_id)).fetchone()
            if not held or held["authorization"] != print_review.canonical(auth).decode():
                raise ControllerError("print_confirmation_binding_mismatch",409)
        if self.guarded_dispatch_validator is None: raise ControllerError("capability_unavailable",409)
        self.guarded_dispatch_validator(binding["worker_id"], binding["process"], auth["client_instance_id"])
        raw = print_review.canonical({"schema_version":1,"controller_id":auth["controller_id"],"session_id":auth["session_id"],
            "printer_id":auth["printer_id"],"artifact_id":auth["artifact"]["artifact_id"],"parameters":{
                "plate_index":auth["artifact"]["plate_index"],"artifact_sha256":auth["artifact"]["sha256"],
                "artifact_byte_count":auth["artifact"]["byte_count"],"project_revision":auth["artifact"]["project_revision"]}})
        stage_row = self.db.execute("SELECT * FROM jobs WHERE id=?",(auth["stage_request_id"],)).fetchone()
        stage = self._job(stage_row) if stage_row else None
        review = self._guarded_context(raw,auth["print_review"],binding["worker_id"],binding["process"],stage,job_id)
        if review != binding["review"]: raise ControllerError("approved_print_review_changed",409)
        now,mono = self.wall(),self.clock()
        if (now < timestamp(auth["issued_at"])-5 or now >= min(timestamp(auth["owner_expires_at"]),timestamp(auth["review_expires_at"])) or
                mono >= self.supervised_deadlines.get(auth["readiness_id"],float("-inf"))):
            raise ControllerError("dispatch_authorization_expired",409)
        if admission and (now >= timestamp(auth["admission_expires_at"]) or mono >= self.dispatch_deadlines.get(auth["authorization_id"],float("-inf"))):
            raise ControllerError("dispatch_authorization_expired",409)
        consumed = self.db.execute("SELECT job,binding FROM job_supervised_print WHERE readiness=?",(auth["readiness_id"],)).fetchone()
        if consumed and (consumed["job"] != job_id or json.loads(consumed["binding"]) != binding): raise ControllerError("supervised_print_consumed",409)
        return review

    def _supervised_ready(self, printer_id, reference=None, artifact_id=None, values=None, job_id=None):
        active = self.supervised_print
        if not active: raise ControllerError("supervised_print_unqualified",409)
        binding = active["binding"];gate = binding["gate"]
        if self.clock() >= active["deadline"] or self.wall() >= timestamp(gate["expires_at"]) or not -5 <= self.wall()-timestamp(gate["observed_at"]) < 15:
            raise ControllerError("supervised_print_expired",409)
        worker = self.worker
        if not worker or worker["id"] != binding["worker_id"] or not 0 <= self.clock()-worker["seen"] <= WORKER_FRESHNESS or (worker["printer"] is not None and worker["printer"].get("id") != printer_id) or printer_id != gate["printer_id"]:
            raise ControllerError("stale_printer_selection",409)
        captured = self.print_review_context
        if not captured or captured["worker_id"] != worker["id"] or self.clock() >= captured["observation_deadline"] or captured["value"]["observation"]["observed_at"] != gate["observed_at"] or not 0 <= self.clock()-captured["seen"] < 15 or any(binding["review"][k] != captured["value"][k] for k in ("adapter","target","artifact","mapping","options")):
            raise ControllerError("stale_print_review",409)
        if reference is not None:
            try: print_dispatch.reference(reference)
            except print_review.ReviewInvalid: raise ControllerError("print_review_binding_mismatch",409) from None
            if print_review.canonical(reference) != print_review.canonical(gate["print_review"]): raise ControllerError("print_review_binding_mismatch",409)
        if values is not None and (artifact_id != gate["artifact"]["artifact_id"] or any(values[k] != gate["artifact"][v] for k,v in (("plate_index","plate_index"),("artifact_sha256","sha256"),("artifact_byte_count","byte_count"),("project_revision","project_revision")))):
            raise ControllerError("print_review_binding_mismatch",409)
        stage = self.db.execute("SELECT * FROM jobs WHERE id=?",(gate["stage_request_id"],)).fetchone()
        expected_stage = {"plate_index":gate["artifact"]["plate_index"],"artifact_sha256":gate["artifact"]["sha256"],"artifact_byte_count":gate["artifact"]["byte_count"]}
        if (not stage or stage["kind"] != "prepare_print" or stage["state"] != "succeeded" or stage["printer"] != printer_id or stage["artifact"] != gate["artifact"]["artifact_id"] or json.loads(stage["parameters"]) != expected_stage or self._preparation_origins.get(stage["id"]) != (self.controller_id,self.session_id)):
            raise ControllerError("prepared_stage_unqualified",409)
        if self.db.execute("SELECT 1 FROM jobs WHERE kind='prepare_print' AND printer=? AND state IN ('accepted','awaiting_execution','running','uncertain')",(printer_id,)).fetchone():
            raise ControllerError("prepared_stage_unresolved",409)
        consumed = self.db.execute("SELECT job FROM job_print_reviews WHERE review=?",(gate["print_review"]["review_id"],)).fetchone()
        if consumed and consumed["job"] != job_id: raise ControllerError("print_review_consumed",409)
        row = self.db.execute("SELECT job,binding FROM job_supervised_print WHERE readiness=?",(gate["readiness_id"],)).fetchone()
        if row and (row["job"] != job_id or json.loads(row["binding"]) != binding): raise ControllerError("supervised_print_consumed",409)
        if self._physical_uncertainty_blocks(printer_id,
                serial=self._review_serial(binding["review"]),
                observed_at=gate["observed_at"], reviewed_at=timestamp(binding["review"]["observation"]["observed_at"]), job_id=job_id):
            raise ControllerError("printer_action_unresolved",409)
        self._bound_artifact(gate["artifact"]["artifact_id"], {"artifact_sha256":gate["artifact"]["sha256"],"artifact_byte_count":gate["artifact"]["byte_count"],"plate_index":gate["artifact"]["plate_index"]})
        self._supervised_artifact_bytes(gate["artifact"])
        return binding

    def _supervised_artifact_bytes(self, artifact):
        path = self.artifacts / (artifact["sha256"] + "-" + artifact["artifact_id"] + ".3mf")
        row = self.db.execute("SELECT path FROM artifacts WHERE id=?",(artifact["artifact_id"],)).fetchone()
        if not row or Path(row["path"]) != path: raise ControllerError("artifact_binding_mismatch",409)
        try:
            fd = os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_CLOEXEC)
            with os.fdopen(fd,"rb") as stream:
                before = os.fstat(stream.fileno())
                if not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or stat.S_IMODE(before.st_mode)!=0o400 or before.st_nlink!=1 or before.st_size != artifact["byte_count"]: raise OSError()
                digest=hashlib.sha256()
                while data:=stream.read(CHUNK): digest.update(data)
                after=os.fstat(stream.fileno())
                named=path.lstat()
                if ((before.st_dev,before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns)!=(after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns) or (named.st_dev,named.st_ino)!=(after.st_dev,after.st_ino) or digest.hexdigest()!=artifact["sha256"]): raise OSError()
        except OSError: raise ControllerError("artifact_binding_mismatch",409) from None

    def _job_ready(self, row):
        record = self.db.execute("SELECT binding FROM job_supervised_print WHERE job=?",(row["id"],)).fetchone() if row["kind"] == "print" else None
        if record and json.loads(record["binding"]).get("mode") == dispatch_authorization.MODE:
            return self._guarded_ready(json.loads(record["binding"]), job_id=row["id"])
        if record:
            binding = self._supervised_ready(row["printer"],artifact_id=row["artifact"],values=json.loads(row["parameters"]),job_id=row["id"])
            return binding["review"]
        if row["kind"] in ("home", "jog") and self.motion_controls is not None:
            self._motion_ready(row["kind"], row["printer"], self._motion_status(), job_id=row["id"])
        else:
            self._ready(row["kind"],row["printer"],job_id=row["id"])
        return self._job_review_ready(row) if row["kind"] == "print" else None

    def _ready(self, kind, printer_id, *, job_id=None):
        worker = self.worker
        if kind == "set_chamber_light":
            lamp = self._fresh_chamber_light()
            if not lamp or not lamp["qualified"]:
                raise ControllerError("capability_unavailable", 409)
            if lamp["snapshot"]["printer_id"] != printer_id:
                raise ControllerError("stale_printer_selection", 409)
            if self.db.execute("SELECT 1 FROM jobs WHERE printer=? AND kind='set_chamber_light' AND id!=? AND (state IN ('accepted','awaiting_execution','running') OR (state='uncertain' AND NOT EXISTS (SELECT 1 FROM job_chamber_light_acknowledgments WHERE job=jobs.id))) LIMIT 1", (printer_id, job_id or "")).fetchone():
                raise ControllerError("chamber_light_action_unresolved", 409)
            return
        if not worker or self.clock() - worker["seen"] > WORKER_FRESHNESS or not worker["capabilities"].get(kind):
            raise ControllerError("capability_unavailable", 409)
        printer = worker["printer"]
        if not printer or printer["id"] != printer_id or not -5 <= self.wall() - timestamp(printer["observed_at"]) <= 30:
            raise ControllerError("stale_printer_selection", 409)
        if kind not in ("refresh_status", "prepare_print") and printer["state"] != "idle":
            raise ControllerError("printer_not_idle", 409)
        if kind not in ("refresh_status", "prepare_print") and printer["cloud_connected"] is not True:
            raise ControllerError("cloud_state_unverified", 409)
        if kind in PHYSICAL_START_KINDS and self._physical_uncertainty_blocks(printer_id,
                serial=(printer.get("identity") or {}).get("serial_sha256"), observed_at=printer["observed_at"], job_id=job_id):
            raise ControllerError("printer_action_unresolved", 409)

    def _motion_status(self):
        if self.motion_controls is None:
            return None
        try:
            value = self.motion_controls.status()
            actions = {"home"} | {axis + sign + str(step) for axis in "xyz"
                                   for sign in ("Minus", "Plus") for step in (1, 10)}
            if (type(value) is not dict or type(value.get("schema_version")) is not int or value["schema_version"] != 1 or
                    type(value.get("actions")) is not dict or set(value["actions"]) != actions or
                    any(type(v) is not bool for v in value["actions"].values()) or
                    not self.worker or not self.worker["printer"] or
                    value.get("printer_id") != self.worker["printer"]["id"]):
                return None
            # A configured label/ID is not a physical printer identity. The
            # published identity (Bambu Connect's selection when its window can
            # be read, otherwise the report stream itself) must carry the
            # report transport's authenticated serial before advertising or
            # admitting. (Owner's decision, 11 Nov 2026: the stream alone is
            # enough, so movement does not wait for the Connect window.)
            proof = self.worker["printer"].get("identity")
            if (type(proof) is not dict or set(proof) != {"schema_version", "serial_sha256", "source"} or
                    type(proof["schema_version"]) is not int or proof["schema_version"] != 1 or
                    type(proof["serial_sha256"]) is not str or re.fullmatch(r"[0-9a-f]{64}", proof["serial_sha256"]) is None or
                    proof["source"] not in PRINTER_IDENTITY_SOURCES or
                    proof["serial_sha256"] != value.get("serial_sha256")):
                return None
            return json.loads(json.dumps(value, allow_nan=False))
        except Exception:
            return None

    def _motion_ready(self, kind, printer_id, status, *, job_id=None, reviewed_at=None):
        # Local manual movement has its own authenticated report/qualified UI
        # readiness. Cloud connectivity is not invented and print/thermal
        # admission continues to use the unchanged generic _ready contract.
        worker = self.worker
        if not worker or not 0 <= self.clock() - worker["seen"] <= WORKER_FRESHNESS:
            raise ControllerError("capability_unavailable", 409)
        printer = worker["printer"]
        if (not printer or printer["id"] != printer_id or
                not -5 <= self.wall() - timestamp(printer["observed_at"]) <= 30):
            raise ControllerError("stale_printer_selection", 409)
        if printer["state"] not in ("idle", "unknown"):
            raise ControllerError("printer_not_idle", 409)
        if status is None or status.get("printer_id") != printer_id:
            raise ControllerError("motion_control_unavailable", 409)
        if status.get("idle") is not True or status.get("upgrading") is not False:
            raise ControllerError("printer_not_idle", 409)
        for previous in self.db.execute(
                "SELECT * FROM jobs WHERE printer=? AND state='uncertain' AND kind IN (?,?,?,?)",
                (printer_id, *PHYSICAL_START_KINDS)).fetchall():
            # A validated stopped-Print receipt does not rewrite its unknown
            # history. It can permit a separately reviewed later motion intent;
            # every other uncertain physical action still blocks. Never revive
            # a previously queued command or refresh an older review into consent.
            if self._motion_resolution_allows(previous, status["serial_sha256"], status["observed_at"],
                    reviewed_at=reviewed_at, job_id=job_id):
                if job_id is not None:
                    bound = self.motion_binding(job_id)
                    resolved = timestamp(self._motion_resolution(previous)["resolved_at"])
                    if bound is None or timestamp(json.loads(bound.context_json)["observedAt"]) <= resolved:
                        raise ControllerError("printer_action_unresolved", 409)
                continue
            receipt = self.print_tracking.additions(previous).get("print_resolution") if previous["kind"] == "print" else None
            try:
                if (receipt is None or receipt["kind"] not in ("owner_acknowledged_unknown", "connect_terminal_after_start") or
                        receipt["last"]["phase"] not in ("finished", "failed", "cancelled") or
                        receipt["last"]["serial_sha256"] != status["serial_sha256"]):
                    raise ValueError()
                resolved = timestamp(receipt["recorded_at"])
                if timestamp(status["observed_at"]) <= resolved or (reviewed_at is not None and reviewed_at <= resolved):
                    raise ValueError()
                if job_id is not None:
                    candidate = self.db.execute("SELECT created FROM jobs WHERE id=?", (job_id,)).fetchone()
                    binding = self.motion_binding(job_id)
                    if (candidate is None or candidate["created"] <= resolved or binding is None or
                            timestamp(json.loads(binding.context_json)["observedAt"]) <= resolved):
                        raise ValueError()
            except (ValueError, TypeError, KeyError, ControllerError):
                raise ControllerError("printer_action_unresolved", 409) from None
        if self.db.execute(
                "SELECT 1 FROM jobs WHERE printer=? AND id!=? AND state IN ('accepted','awaiting_execution','running') AND kind IN (?,?,?,?,?) LIMIT 1",
                (printer_id, job_id or "", *PHYSICAL_START_KINDS, "ams_dry_stop")).fetchone():
            raise ControllerError("printer_action_pending", 409)
        actions = status["actions"]
        if not (actions["home"] if kind == "home" else any(value for key, value in actions.items() if key != "home")):
            raise ControllerError("motion_control_unavailable", 409)

    @staticmethod
    def _motion_review_reference(value):
        keys = {"schema_version", "provider_id", "adapter_session_id", "selection_generation", "hardware_generation", "snapshot_id"}
        try:
            if (type(value) is not dict or set(value) != keys or type(value["schema_version"]) is not int or
                    value["schema_version"] != 1 or any(type(value[k]) is not int or not 0 <= value[k] < 2**53
                        for k in ("selection_generation", "hardware_generation"))):
                raise ValueError()
            normalized = dict(value)
            for key in ("provider_id", "adapter_session_id", "snapshot_id"):
                normalized[key] = identity(value[key])
            return json.dumps(normalized, sort_keys=True, separators=(",", ":"))
        except (ValueError, TypeError, KeyError, ControllerError):
            raise ControllerError("invalid_motion_review", 400) from None

    def _issue_motion_review(self, status):
        """Record only a DTO actually published by status(), never POST's refresh.

        Cache is process/session-local; the admitted context is persisted with
        its job. Repeated GET of a known snapshot never renews its original age.
        """
        from .motion_control import MAX_AGE
        try:
            reference = {key: status[key] for key in ("schema_version", "provider_id", "adapter_session_id",
                         "selection_generation", "hardware_generation", "snapshot_id")}
            key = self._motion_review_reference(reference)
            now, mono = self.wall(), self.clock()
            context = {"printerID": status["printer_id"], "sessionID": status["adapter_session_id"],
                "snapshotID": status["snapshot_id"], "observedAt": status["observed_at"],
                "selectionGeneration": status["selection_generation"], "hardwareGeneration": status["hardware_generation"],
                "homeFlag": status["home_flags"], "idle": status["idle"], "upgrading": status["upgrading"]}
            encoded = json.dumps(context, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()
            previous = self._issued_motion_reviews.get(key)
            if previous is not None:
                if (previous["context"] != encoded or previous["serial"] != status["serial_sha256"] or
                        previous["actions"] != status["actions"]):
                    # A snapshot identity cannot describe different facts, even
                    # if an erroneous provider later returns the original data.
                    previous["invalidated"] = True
                return (not previous.get("invalidated", False) and mono < previous["deadline"]
                        and abs((now - previous["issued_at"]) - (mono - previous["issued_uptime"])) <= .25)
            age = now - timestamp(status["observed_at"])
            if not 0 <= age < MAX_AGE:
                return False
            # Purge other expired records, never replace the current known key.
            # Runtime.status independently checks original receive uptime and a
            # newer report always owns a new snapshot UUID, including equal data.
            self._issued_motion_reviews = {k: v for k, v in self._issued_motion_reviews.items()
                                           if v.get("invalidated", False) or mono < v["deadline"]}
            if len(self._issued_motion_reviews) >= 4096:
                return False
            self._issued_motion_reviews[key] = {"context": encoded, "serial": status["serial_sha256"],
                "actions": dict(status["actions"]), "issued_at": now, "issued_uptime": mono,
                "deadline": mono + MAX_AGE - age}
            return True
        except (ValueError, TypeError, KeyError, ControllerError):
            return False

    def _reviewed_motion_binding(self, reference, bound, job):
        from .motion_control import CONTEXT_KEYS
        key = self._motion_review_reference(reference)
        reference = json.loads(key)
        issued = self._issued_motion_reviews.get(key)
        now, mono = self.wall(), self.clock()
        if (issued is None or issued.get("invalidated", False) or mono >= issued["deadline"] or
                not 0 <= mono - issued["issued_uptime"] or
                abs((now - issued["issued_at"]) - (mono - issued["issued_uptime"])) > .25):
            raise ControllerError("motion_review_expired", 409)
        original = parse_json(issued["context"])
        current = parse_json(bound.context_json)
        if (bound.provider_id != reference["provider_id"] or bound.serial_sha256 != issued["serial"] or
                set(original) != CONTEXT_KEYS or set(current) != CONTEXT_KEYS or
                any(original[k] != current[k] for k in CONTEXT_KEYS - {"snapshotID", "observedAt"})):
            raise ControllerError("motion_review_changed", 409)
        values = job["parameters"]
        action = "home" if job["kind"] == "home" else values["axis"] + ("Minus" if values["distance_mm"] < 0 else "Plus") + str(int(abs(values["distance_mm"])))
        if issued["actions"].get(action) is not True:
            raise ControllerError("motion_review_changed", 409)
        # Preserve the exact reviewed snapshot/time, not the latest equivalent
        # report. Adapter revalidation may observe newer data without renewing it.
        return replace(bound, context_json=issued["context"]), issued["deadline"]

    def _motion_binding_record(self, bound, job):
        from .motion_control import CONTEXT_KEYS, MotionQueuedBinding
        try:
            if (type(bound) is not MotionQueuedBinding or
                    (bound.job_id, bound.kind, bound.printer_id, bound.controller_session_id) !=
                    (job["id"], job["kind"], job["printer_id"], self.session_id) or
                    bound.kind not in ("home", "jog") or type(bound.serial_sha256) is not str or
                    re.fullmatch(r"[0-9a-f]{64}", bound.serial_sha256) is None):
                raise ValueError()
            for value in (bound.job_id, bound.controller_session_id, bound.provider_id, bound.qualification_id):
                identity(value)
            for value in (bound.parameters_json, bound.context_json):
                if type(value) is not bytes or not 0 < len(value) <= 4096:
                    raise ValueError()
            canonical = json.dumps(job["parameters"], sort_keys=True, separators=(",", ":"), allow_nan=False).encode()
            if bound.parameters_json != canonical:
                raise ValueError()
            if any(type(value) not in (int, float) or not math.isfinite(value) or value < 0
                   for value in (bound.admitted_at, bound.admitted_uptime)):
                raise ValueError()
            context = parse_json(bound.context_json)
            if set(context) != CONTEXT_KEYS or context.get("printerID") != bound.printer_id:
                raise ValueError()
            timestamp(context["observedAt"])
            metadata = {name: getattr(bound, name) for name in (
                "job_id", "kind", "printer_id", "controller_session_id", "provider_id", "serial_sha256", "qualification_id",
                "admitted_at", "admitted_uptime")}
            return json.dumps(metadata, sort_keys=True, separators=(",", ":")), bound.parameters_json, bound.context_json
        except (ValueError, TypeError, KeyError, AttributeError, ControllerError):
            raise ControllerError("motion_binding_invalid", 409) from None

    def motion_binding(self, job_id):
        """Internal exact durable admission binding; never returned by HTTP jobs."""
        from .motion_control import MotionQueuedBinding
        with self.lock:
            row = self.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (job_id,)).fetchone()
            if row is None:
                return None
            job = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
            try:
                bound = MotionQueuedBinding(**json.loads(row["binding"]), parameters_json=bytes(row["parameters"]),
                                            context_json=bytes(row["context"]))
                self._motion_binding_record(bound, self._job(job))
                return bound
            except (ValueError, TypeError, KeyError, AttributeError, ControllerError):
                raise ControllerError("motion_binding_invalid", 409) from None

    def motion_binding_required(self, job_id):
        with self.lock:
            return self.motion_controls is not None or self.db.execute(
                "SELECT 1 FROM job_motion_bindings WHERE job=?", (job_id,)).fetchone() is not None

    @staticmethod
    def _review_serial(review):
        value = review.get("target", {}).get("serial")
        return hashlib.sha256(value.encode()).hexdigest() if type(value) is str and value else None

    def _motion_resolution(self, row):
        """Expose only a revalidated, exact historical receipt, never audit data."""
        from . import motion_resolution
        if row["kind"] not in ("home", "jog") or row["state"] != "uncertain":
            return None
        saved = self.db.execute("SELECT body FROM job_motion_resolutions WHERE job=?", (row["id"],)).fetchone()
        held = self.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (row["id"],)).fetchone()
        if held is None:
            return None
        try:
            if saved is not None:
                return motion_resolution.validated_receipt(parse_json(saved["body"].encode()), row, held, self.wall())
            saved = self.db.execute("SELECT * FROM job_motion_acknowledgments WHERE job=?", (row["id"],)).fetchone()
            if saved is not None:
                audit = parse_json(saved["body"].encode())
                receipt = motion_resolution.validated_acknowledgment(audit, row, held, self.wall())
                if (saved["acknowledgment"] != receipt["acknowledgment_id"] or
                        saved["request_sha"] != motion_resolution.digest(motion_resolution.canonical(audit["request"]))):
                    raise ValueError()
                # Internal normalized serial only. The legacy public job field
                # continues to expose its original verified_no_input schema.
                return {**receipt, "serial_sha256": receipt["printer_serial_sha256"]}
            return None
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError, ControllerError):
            return None

    def _motion_acknowledgment_external_block(self):
        """Read other ledgers before taking the service lock; never nest locks."""
        if self.lan_print_block() is not None:
            return True
        try:
            return self.bridge_print is not None and self.bridge_print.blocking_job() is not None
        except Exception:
            return True

    def acknowledge_motion(self, job_id, raw):
        """Append an owner's safety review. Never execute or rewrite history."""
        from . import motion_resolution
        job_id = identity(job_id)
        try:
            request = motion_resolution.acknowledgment_request(parse_json(raw))
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError, ControllerError):
            raise ControllerError("invalid_motion_acknowledgment") from None
        request_sha = motion_resolution.digest(motion_resolution.canonical(request))
        external_block = self._motion_acknowledgment_external_block()
        # Independent of _motion_status: an unavailable legacy selected UI is
        # not authenticated MQTT evidence. A host without this runtime refuses.
        try:
            observation = self.motion_controls.status() if self.motion_controls is not None else None
        except Exception:
            observation = None
        with self.transaction():
            owner = self.print_tracking.owner_client_id or self.paired_client_id
            if (request["controller_id"] != self.controller_id or request["session_id"] != self.session_id or
                    (owner is not None and request["client_instance_id"] != owner)):
                raise ControllerError("motion_acknowledgment_binding_mismatch", 409)
            row = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
            held = self.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (job_id,)).fetchone()
            saved = self.db.execute("SELECT * FROM job_motion_acknowledgments WHERE job=? OR acknowledgment=?",
                (job_id, request["acknowledgment_id"])).fetchone()
            if saved is not None:
                if (saved["job"] != job_id or saved["acknowledgment"] != request["acknowledgment_id"] or
                        saved["request_sha"] != request_sha):
                    raise ControllerError("motion_acknowledgment_changed", 409)
                try:
                    audit = parse_json(saved["body"].encode())
                    receipt = motion_resolution.validated_acknowledgment(audit, row, held, self.wall())
                    if motion_resolution.canonical(audit["request"]) != motion_resolution.canonical(request):
                        raise ValueError()
                except (ValueError, TypeError, KeyError, AttributeError, OverflowError, ControllerError):
                    raise ControllerError("motion_acknowledgment_binding_mismatch", 409) from None
                return {"resolution": receipt}
            task_table = self.db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='task_control_requests'").fetchone()
            task_pending = task_table is not None and self.db.execute(
                "SELECT 1 FROM task_control_requests WHERE state IN ('accepted','running','uncertain') LIMIT 1").fetchone() is not None
            if (external_block or task_pending or self.device_recovery_in_progress or self.claims or self.reconcile_pending or
                    self.reconcile_claim or self.db.execute("SELECT 1 FROM jobs WHERE state IN ('accepted','awaiting_execution','running') LIMIT 1").fetchone()):
                raise ControllerError("motion_acknowledgment_pending_work", 409)
            if self.db.execute("SELECT 1 FROM job_motion_resolutions WHERE job=?", (job_id,)).fetchone():
                raise ControllerError("motion_acknowledgment_changed", 409)
            try:
                audit = motion_resolution.acknowledgment_audit(request, observation, row, held, self.wall())
                encoded = motion_resolution.canonical(audit)
                if len(encoded) > MAX_JSON:
                    raise ValueError()
            except (ValueError, TypeError, KeyError, AttributeError, OverflowError, ControllerError):
                raise ControllerError("motion_acknowledgment_unavailable", 409) from None
            self.db.execute("INSERT INTO job_motion_acknowledgments VALUES(?,?,?,?)",
                (job_id, request["acknowledgment_id"], request_sha, encoded.decode()))
            return {"resolution": dict(audit["receipt"])}

    def import_motion_no_input_resolution(self, job_id, evidence, *, evidence_sha256):
        """Trusted offline operator import ONLY. There is deliberately no HTTP route.

        The operator must re-run the exact bound attestor and pin/age-check the
        original sealed configuration after accepting code/continuity evidence.
        This appends an audit; it never changes or executes the historical job.
        """
        from . import motion_resolution
        job_id = identity(job_id)
        with self.transaction():
            try:
                if motion_resolution.digest(motion_resolution.canonical(evidence)) != sha(evidence_sha256):
                    raise ValueError()
                row = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
                held = self.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (job_id,)).fetchone()
                if row is None or held is None:
                    raise ValueError()
                saved = self.db.execute("SELECT body FROM job_motion_resolutions WHERE job=?", (job_id,)).fetchone()
                if saved is not None:
                    audit = parse_json(saved["body"].encode())
                    receipt = motion_resolution.validated_receipt(audit, row, held, self.wall())
                    if motion_resolution.canonical(audit["evidence"]) != motion_resolution.canonical(evidence):
                        raise ValueError()
                    return receipt
                audit = motion_resolution.make_audit(evidence, row, held, self.wall())
                encoded = motion_resolution.canonical(audit)
                if len(encoded) > MAX_JSON:
                    raise ValueError()
            except (ValueError, TypeError, KeyError, AttributeError, OverflowError, ControllerError):
                raise ControllerError("motion_resolution_invalid", 409) from None
            if (self.claims or self.db.execute("SELECT 1 FROM jobs WHERE state IN ('accepted','awaiting_execution','running')").fetchone()):
                raise ControllerError("motion_resolution_pending_work", 409)
            self.db.execute("INSERT INTO job_motion_resolutions VALUES(?,?)", (job_id, encoded.decode()))
            return dict(audit["receipt"])

    def _motion_resolution_allows(self, row, serial, observed_at, *, reviewed_at=None, job_id=None):
        receipt = self._motion_resolution(row)
        if receipt is None:
            return False
        try:
            resolved = timestamp(receipt["resolved_at"])
            if (sha(serial) != receipt["serial_sha256"] or timestamp(observed_at) <= resolved or
                    (reviewed_at is not None and reviewed_at <= resolved)):
                return False
            if job_id is not None:
                candidate = self.db.execute("SELECT created FROM jobs WHERE id=?", (job_id,)).fetchone()
                if candidate is None or candidate["created"] <= resolved:
                    return False
            return True
        except (ValueError, TypeError, KeyError, ControllerError):
            return False

    def _physical_uncertainty_blocks(self, printer_id, *, serial=None, observed_at=None, reviewed_at=None, job_id=None):
        return any(not self._motion_resolution_allows(row, serial, observed_at, reviewed_at=reviewed_at, job_id=job_id)
            for row in self.db.execute("SELECT * FROM jobs WHERE printer=? AND state='uncertain' AND kind IN (?,?,?,?)",
                (printer_id, *PHYSICAL_START_KINDS)).fetchall())

    def record_motion_worker_outcome(self, job_id, token, response, *, worker_sha256):
        """Retain one bounded reply before interpretation; never alter a job.

        This internal-only receipt is tied to the existing running claim and
        immutable motion binding. It cannot grant a retry or resolve uncertainty.
        """
        from .motion_control import sanitized_worker_outcome
        with self.transaction():
            row = self._claim(job_id, token)
            binding = self.motion_binding(job_id)
            if row["state"] != "running" or row["kind"] not in ("home", "jog") or binding is None:
                raise ControllerError("invalid_motion_outcome_receipt", 409)
            if self.db.execute("SELECT 1 FROM job_motion_worker_outcomes WHERE job=?", (job_id,)).fetchone():
                raise ControllerError("motion_outcome_already_recorded", 409)
            receipt = sanitized_worker_outcome(response, binding, worker_sha256=worker_sha256,
                received_at=utc(self.wall()), received_uptime=self.clock())
            encoded = json.dumps(receipt, sort_keys=True, separators=(",", ":"), allow_nan=False)
            if len(encoded.encode()) > 4096:
                raise ControllerError("invalid_motion_outcome_receipt", 409)
            self.db.execute("INSERT INTO job_motion_worker_outcomes VALUES(?,?)", (job_id, encoded))

    def _fresh_chamber_light(self):
        lamp, worker = self.chamber_light, self.worker
        if (not lamp or not worker or lamp["worker_id"] != worker["id"] or lamp["session_id"] != self.session_id or
                not 0 <= self.clock() - worker["seen"] <= WORKER_FRESHNESS or self.clock() >= lamp["deadline"] or
                not -1 <= self.wall() - timestamp(lamp["snapshot"]["observed_at"]) < WORKER_FRESHNESS or
                (worker["printer"] is not None and worker["printer"]["id"] != lamp["snapshot"]["printer_id"])):
            return None
        return lamp

    def publish_chamber_light(self, worker_id, snapshot, *, qualified=False):
        expected = {"schema_version", "printer_id", "state", "observed_at", "process_id", "window_id", "selected_printer_label_verified", "online_verified"}
        if (type(qualified) is not bool or not isinstance(snapshot, dict) or set(snapshot) not in (expected, expected | {"name"}) or
                ("name" in snapshot and (not isinstance(snapshot["name"], str) or not 1 <= len(snapshot["name"].encode("utf-8")) <= 256 or
                    any(ord(c) < 32 or ord(c) == 127 for c in snapshot["name"]))) or
                type(snapshot["schema_version"]) is not int or snapshot["schema_version"] != 1 or
                not isinstance(snapshot["printer_id"], str) or not 1 <= len(snapshot["printer_id"]) <= 256 or
                snapshot["state"] not in ("on", "off") or snapshot["selected_printer_label_verified"] is not True or snapshot["online_verified"] is not True or
                any(type(snapshot[k]) is not int or snapshot[k] <= 0 for k in ("process_id", "window_id"))):
            raise ControllerError("invalid_chamber_light_snapshot")
        age = self.wall() - timestamp(snapshot["observed_at"])
        if not -1 <= age < WORKER_FRESHNESS:
            raise ControllerError("stale_chamber_light_observation", 409)
        with self.transaction():
            if not self.worker or self.worker["id"] != worker_id:
                raise ControllerError("invalid_worker")
            self.chamber_light = {"worker_id": worker_id, "session_id": self.session_id, "snapshot": dict(snapshot),
                                  "qualified": qualified, "deadline": self.clock() + min(WORKER_FRESHNESS, WORKER_FRESHNESS - age)}

    def clear_chamber_light(self):
        with self.transaction():
            self.chamber_light = None

    def _chamber_light_acknowledgment_request(self, job_id, raw, worker_id, printer_id):
        job_id = identity(job_id)
        body = parse_json(raw)
        if (set(body) != {"controller_id", "session_id", "printer_id"} or
                identity(body.get("controller_id")) != self.controller_id or
                identity(body.get("session_id")) != self.session_id):
            raise ControllerError("stale_controller_session", 409)
        row = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
        if not row:
            raise ControllerError("job_not_found", 404)
        if row["kind"] != "set_chamber_light":
            raise ControllerError("chamber_light_acknowledgment_not_supported", 409)
        if row["state"] != "uncertain":
            raise ControllerError("job_not_uncertain", 409)
        if body["printer_id"] != row["printer"] or printer_id != row["printer"]:
            raise ControllerError("stale_printer_selection", 409)
        saved = self.db.execute("SELECT body FROM job_chamber_light_acknowledgments WHERE job=?", (job_id,)).fetchone()
        if saved:
            acknowledgment = json.loads(saved["body"])
            if (acknowledgment["controller_id"] != self.controller_id or
                    acknowledgment["session_id"] != self.session_id):
                raise ControllerError("stale_controller_session", 409)
            return row, acknowledgment
        worker = self.worker
        if (not worker or worker["id"] != worker_id or not 0 <= self.clock() - worker["seen"] <= WORKER_FRESHNESS):
            raise ControllerError("capability_unavailable", 409)
        if worker["printer"] is not None and worker["printer"]["id"] != printer_id:
            raise ControllerError("stale_printer_selection", 409)
        return row, None

    def _chamber_light_acknowledgment_response(self, row, acknowledgment):
        # This proof is the original fresh read at acknowledgment, never renewed
        # by a lost-reply replay. The uncertain job/result remain historical.
        proof = {"schema_version": 1, "printer_id": acknowledgment["printer_id"], "state": acknowledgment["state"],
                 "observed_at": acknowledgment["observed_at"], "process_id": acknowledgment["process_id"],
                 "window_id": acknowledgment["window_id"], "selected_printer_label_verified": True, "online_verified": True}
        return {"job": self._job(row), "chamber_light": proof}

    def chamber_light_acknowledgment_preflight(self, job_id, raw, *, worker_id, printer_id):
        with self.transaction():
            self._expire()
            row, saved = self._chamber_light_acknowledgment_request(job_id, raw, worker_id, printer_id)
            return self._chamber_light_acknowledgment_response(row, saved) if saved else None

    def record_chamber_light_acknowledgment(self, job_id, raw, *, worker_id, printer_id, snapshot):
        """Trusted read-only callback only. No uncertain job is reclassified."""
        with self.transaction():
            self._expire()
            row, saved = self._chamber_light_acknowledgment_request(job_id, raw, worker_id, printer_id)
            if saved:
                return self._chamber_light_acknowledgment_response(row, saved)
            current = self._fresh_chamber_light()
            if not current or not current["qualified"] or current["snapshot"] != snapshot or snapshot["printer_id"] != row["printer"]:
                raise ControllerError("chamber_light_acknowledgment_unavailable", 409)
            acknowledgment = {"schema_version": 1, "job_id": row["id"], "printer_id": row["printer"],
                "controller_id": self.controller_id, "session_id": self.session_id, "acknowledged_at": utc(self.wall()),
                "state": snapshot["state"], "observed_at": snapshot["observed_at"], "process_id": snapshot["process_id"],
                "window_id": snapshot["window_id"], "source": "studio_reported_state", "prior_outcome": "unknown"}
            self.db.execute("INSERT INTO job_chamber_light_acknowledgments VALUES(?,?)", (row["id"], json.dumps(acknowledgment)))
            return self._chamber_light_acknowledgment_response(row, acknowledgment)

    def authorize_chamber_light_dispatch(self, job_id, token):
        with self.transaction():
            row = self._claim(job_id, token)
            if row["kind"] != "set_chamber_light" or row["state"] != "running":
                raise ControllerError("invalid_transition", 409)
            self._ready(row["kind"], row["printer"], job_id=job_id)
            snapshot = self._fresh_chamber_light()["snapshot"]
            binding = {"job_id": job_id, "printer_id": row["printer"], "desired_state": "on" if json.loads(row["parameters"])["on"] else "off",
                       "initial_state": snapshot["state"], "process_id": snapshot["process_id"], "window_id": snapshot["window_id"]}
            if self.db.execute("SELECT 1 FROM job_chamber_light WHERE job=?", (job_id,)).fetchone():
                raise ControllerError("chamber_light_dispatch_already_authorized", 409)
            self.db.execute("INSERT INTO job_chamber_light VALUES(?,?)", (job_id, json.dumps(binding)))
            return binding

    def publish_print_review_context(self, worker_id, context):
        """Trusted adapter-only publication. It never publishes capabilities."""
        try:
            value = print_review.validate_context(context)
        except print_review.ReviewInvalid:
            raise ControllerError("invalid_print_review_context") from None
        with self.lock:
            if not self.worker or self.worker["id"] != worker_id or (self.worker["printer"] or {}).get("id") != value["target"]["printer_id"]:
                raise ControllerError("stale_printer_selection", 409)
            seen, now = self.clock(), self.wall()
            remaining = max(0, print_review.OBSERVATION_TTL - max(0, now - timestamp(value["observation"]["observed_at"]))) if value["observation"]["observed_at"] is not None else 0
            self.print_review_context = {"worker_id": worker_id, "seen": seen, "value": value,
                                         "observation_deadline": seen + remaining}

    def _review_context_blockers(self, context):
        reasons = print_review.blockers(context, self.wall())
        worker = self.worker
        if not worker or self.clock() - worker["seen"] > WORKER_FRESHNESS or (worker["printer"] or {}).get("id") != context["target"]["printer_id"]:
            reasons.append("review_worker_unavailable")
        captured = self.print_review_context
        if not captured or self.clock() - captured["seen"] >= print_review.OBSERVATION_TTL or (worker and captured["worker_id"] != worker["id"]):
            reasons.append("review_context_stale")
        if self.paired_client_id is None:
            reasons.append("paired_client_unqualified")
        return sorted(set(reasons))

    def _print_review_intent(self, raw):
        body = parse_json(raw)
        expected = {"schema_version", "controller_id", "session_id", "printer_id", "artifact_id", "parameters"}
        if set(body) != expected or type(body.get("schema_version")) is not int or body["schema_version"] != 1:
            raise ControllerError("invalid_print_review")
        if identity(body["controller_id"]) != self.controller_id or identity(body["session_id"]) != self.session_id:
            raise ControllerError("stale_controller_session", 409)
        printer_id = body["printer_id"]
        if not isinstance(printer_id, str) or not 1 <= len(printer_id) <= 256:
            raise ControllerError("invalid_print_review")
        values = body["parameters"]
        parameters("print", values)
        body["artifact_id"] = identity(body["artifact_id"])
        return body

    def clear_print_review_context(self):
        with self.lock:
            self.print_review_context = None

    def resolved_preparation_for_review(self, raw, worker_id, *, trusted_printer_id=None, verified_observed_at=None,
                                       allow_historical_uncertain=False):
        """Current-session exact resolved stage only; historical rows cannot infer origin."""
        body = self._print_review_intent(raw)
        with self.transaction():
            self._bound_artifact(body["artifact_id"], body["parameters"])
            trusted_target = trusted_printer_id == body["printer_id"]
            if trusted_printer_id is not None and not trusted_target:
                raise ControllerError("stale_printer_selection", 409)
            # Only the serialized trusted callback supplies this after checking
            # actual serial/process/stage proof. It renews no hardware timestamp:
            # use the oldest helper proof and the unchanged observation TTL.
            verified_fresh = (trusted_target and isinstance(verified_observed_at, str) and
                              -5 <= self.wall() - timestamp(verified_observed_at) < print_review.OBSERVATION_TTL)
            if verified_observed_at is not None and not verified_fresh:
                raise ControllerError("stale_printer_selection", 409)
            if (not self.worker or self.worker["id"] != worker_id or
                    self.clock() - self.worker["seen"] < 0 or
                    (self.clock() - self.worker["seen"] > WORKER_FRESHNESS and not verified_fresh) or
                    (self.worker["printer"] is None and not trusted_target) or
                    (self.worker["printer"] is not None and self.worker["printer"].get("id") != body["printer_id"])):
                raise ControllerError("stale_printer_selection", 409)
            rows = self.db.execute("SELECT * FROM jobs WHERE kind='prepare_print' AND printer=?", (body["printer_id"],)).fetchall()
            # A read-only review can observe the exact current-session package
            # despite historical uncertainty about another imported artifact.
            # Keep that history unchanged. Active work, inspection reservations,
            # and uncertainty about this artifact still block the observation.
            # Dispatch independently retains its broader unresolved-stage gate.
            if (self.reconcile_pending is not None or self.reconcile_claim is not None or
                    any(row["state"] in ("accepted", "awaiting_execution", "running") or
                        (row["state"] == "uncertain" and
                         (not allow_historical_uncertain or row["artifact"] == body["artifact_id"]))
                        for row in rows)):
                raise ControllerError("prepared_stage_unresolved", 409)
            expected = {key: body["parameters"][key] for key in ("plate_index", "artifact_sha256", "artifact_byte_count")}
            matches = [row for row in rows if row["state"] == "succeeded" and row["artifact"] == body["artifact_id"]
                       and json.loads(row["parameters"]) == expected
                       and self._preparation_origins.get(row["id"]) == (self.controller_id, self.session_id)]
            if len(matches) != 1:
                raise ControllerError("prepared_stage_ambiguous" if len(matches) > 1 else "prepared_stage_unqualified", 409)
            row = matches[0]
            result = json.loads(row["result"]) if row["result"] else None
            if not isinstance(result, dict) or set(result) != {"evidence", "details"} or result.get("evidence") not in PREPARATION_EVIDENCE:
                raise ControllerError("prepared_stage_unqualified", 409)
            self._validate_bound_result(row, result)
            return body, self._job(row)

    def issue_print_review(self, raw):
        """Freeze uploaded intent against trusted observations; blocked reviews are readable."""
        body = self._print_review_intent(raw)
        values, printer_id, artifact_id = body["parameters"], body["printer_id"], body["artifact_id"]
        with self.transaction():
            self._bound_artifact(artifact_id, values)
            captured = self.print_review_context
            context = captured["value"] if captured else print_review.empty_context(printer_id)
            if context["target"]["printer_id"] != printer_id:
                raise ControllerError("stale_printer_selection", 409)
            artifact = {"artifact_id": artifact_id, "sha256": values["artifact_sha256"],
                        "byte_count": values["artifact_byte_count"], "plate_index": values["plate_index"],
                        "project_revision": values["project_revision"]}
            if context["artifact"] is not None and context["artifact"] != artifact:
                raise ControllerError("print_review_binding_mismatch", 409)
            now = self.wall()
            # The immutable snapshot has its own bounded reading lifetime.
            # Dispatch still independently requires a fresh, unchanged context.
            expiry = now + print_review.REVIEW_TTL
            review_id = str(uuid.uuid4())
            review = {"schema_version": 1, "review_id": review_id, "controller_id": self.controller_id,
                      "session_id": self.session_id, "paired_client_id": self.paired_client_id,
                      **{key: context[key] for key in ("adapter", "target", "mapping", "options", "observation")},
                      "artifact": artifact,
                      "created_at": utc(now), "expires_at": utc(max(now, expiry)),
                      "blockers": self._review_context_blockers(context)}
            encoded = print_review.canonical(review)
            digest = hashlib.sha256(encoded).hexdigest()
            self.db.execute("INSERT INTO print_reviews VALUES(?,?,?)", (review_id, digest, encoded.decode("utf-8")))
            self.review_deadlines[review_id] = self.clock() + max(0, expiry - now)
            return {**json.loads(encoded), "review_sha256": digest}

    def bind_prepared_print_review(self, review, worker_id, process, stage):
        """Record only the trusted current-process origin; never reconstruct on restart."""
        with self.lock:
            self._prepared_review_origins[review["review_id"]] = {
                "sha":review["review_sha256"], "worker_id":worker_id,
                "process":list(process), "stage_request_id":stage["id"]}

    def approved_print_review(self, raw, reference, worker_id, process, stage, *, context=None, allow_consumed=False):
        """Validate one immutable approved choice without creating another review."""
        try: print_dispatch.reference(reference)
        except print_review.ReviewInvalid: raise ControllerError("invalid_print_review",400) from None
        body = self._print_review_intent(raw)
        with self.lock:
            review = self._load_print_review(reference["review_id"])
            if review["review_sha256"] != reference["review_sha256"]:
                raise ControllerError("print_review_digest_mismatch",409)
            if review["controller_id"] != self.controller_id or review["session_id"] != self.session_id or review["paired_client_id"] != self.paired_client_id:
                raise ControllerError("stale_print_review",409)
            if self.wall() >= timestamp(review["expires_at"]) or self.clock() >= self.review_deadlines.get(review["review_id"], float("-inf")):
                raise ControllerError("print_review_expired",409)
            origin = self._prepared_review_origins.get(review["review_id"])
            expected = {"sha":reference["review_sha256"],"worker_id":worker_id,"process":list(process),"stage_request_id":stage["id"]}
            if origin != expected: raise ControllerError("prepared_review_origin_unavailable",409)
            artifact = {"artifact_id":body["artifact_id"],"sha256":body["parameters"]["artifact_sha256"],
                "byte_count":body["parameters"]["artifact_byte_count"],"plate_index":body["parameters"]["plate_index"],
                "project_revision":body["parameters"]["project_revision"]}
            if artifact != review["artifact"] or body["printer_id"] != review["target"]["printer_id"] or (context is not None and any(review[k] != context[k] for k in ("adapter","target","artifact","mapping","options"))):
                raise ControllerError("approved_print_review_changed",409)
            self._supervised_artifact_bytes(artifact)
            if not allow_consumed and self.db.execute("SELECT 1 FROM job_print_reviews WHERE review=?",(review["review_id"],)).fetchone():
                raise ControllerError("print_review_consumed",409)
            return review

    def _load_print_review(self, review_id):
        row = self.db.execute("SELECT * FROM print_reviews WHERE id=?", (identity(review_id),)).fetchone()
        if not row:
            raise ControllerError("print_review_not_found", 404)
        encoded = row["body"].encode("utf-8")
        if hashlib.sha256(encoded).hexdigest() != row["sha"]:
            raise ControllerError("print_review_integrity", 409)
        return {**json.loads(encoded), "review_sha256": row["sha"]}

    def get_print_review(self, review_id):
        with self.lock:
            return self._load_print_review(review_id)

    def _bound_artifact(self, artifact_id, values):
        record = self.db.execute("SELECT * FROM artifacts WHERE id=?", (artifact_id,)).fetchone()
        if (not record or record["sha"] != values["artifact_sha256"] or record["bytes"] != values["artifact_byte_count"] or
                values["plate_index"] not in json.loads(record["plates"])):
            raise ControllerError("artifact_binding_mismatch", 409)

    def _review_ready(self, reference, printer_id, artifact_id, values, job_id=None):
        if not isinstance(reference, dict) or set(reference) != {"schema_version", "review_id", "review_sha256"} or type(reference["schema_version"]) is not int or reference["schema_version"] != 1:
            raise ControllerError("print_review_required", 409)
        review = self._load_print_review(reference["review_id"])
        if sha(reference["review_sha256"]) != review["review_sha256"]:
            raise ControllerError("print_review_digest_mismatch", 409)
        if review["controller_id"] != self.controller_id or review["session_id"] != self.session_id or review["paired_client_id"] != self.paired_client_id:
            raise ControllerError("stale_print_review", 409)
        expected = {"artifact_id": artifact_id, "sha256": values["artifact_sha256"], "byte_count": values["artifact_byte_count"],
                    "plate_index": values["plate_index"], "project_revision": values["project_revision"]}
        if review["artifact"] != expected or review["target"]["printer_id"] != printer_id:
            raise ControllerError("print_review_binding_mismatch", 409)
        if review["blockers"]:
            raise ControllerError("print_review_blocked", 409)
        for previous in self.db.execute("SELECT * FROM jobs WHERE printer=? AND kind IN ('home','jog') AND state='uncertain'", (printer_id,)).fetchall():
            if not self._motion_resolution_allows(previous, self._review_serial(review),
                    review["observation"]["observed_at"], job_id=job_id):
                raise ControllerError("printer_action_unresolved", 409)
        if self.wall() >= timestamp(review["expires_at"]) or self.clock() >= self.review_deadlines.get(review["review_id"], float("-inf")):
            raise ControllerError("print_review_expired", 409)
        captured = self.print_review_context
        if not captured or self._review_context_blockers(captured["value"]) or any(review[k] != captured["value"][k] for k in ("adapter", "target", "artifact", "mapping", "options")):
            raise ControllerError("stale_print_review", 409)
        used = self.db.execute("SELECT job,sha FROM job_print_reviews WHERE review=?", (review["review_id"],)).fetchone()
        if used and (used["job"] != job_id or used["sha"] != review["review_sha256"]):
            raise ControllerError("print_review_consumed", 409)
        if job_id is not None and not used:
            raise ControllerError("print_review_required", 409)
        self._bound_artifact(artifact_id, values)
        return review

    def _job_review_ready(self, row):
        reference = self.db.execute("SELECT review,sha FROM job_print_reviews WHERE job=?", (row["id"],)).fetchone()
        if not reference:
            raise ControllerError("print_review_required", 409)
        return self._review_ready({"schema_version": 1, "review_id": reference["review"], "review_sha256": reference["sha"]},
                                  row["printer"], row["artifact"], json.loads(row["parameters"]), row["id"])

    def authorize_print_dispatch(self, job_id, token):
        """Last ledger check after durable running and immediately before a possible Send."""
        lan_block = self.lan_print_block()   # read before this service's lock (never nested)
        with self.transaction():
            row = self._claim(job_id, token)
            if row["kind"] != "print" or row["state"] != "running":
                raise ControllerError("invalid_transition", 409)
            if self.model_write_block() is not None: raise ControllerError("printer_identity_unavailable", 409)
            self._lan_print_fence(row["kind"], lan_block)
            review = self._job_ready(row)
            record = self.db.execute("SELECT binding,dispatched FROM job_supervised_print WHERE job=?",(job_id,)).fetchone()
            if record:
                if record["dispatched"] is not None: raise ControllerError("print_dispatch_consumed",409)
                binding = json.loads(record["binding"])
                now = self.wall()
                if binding.get("mode") == dispatch_authorization.MODE:
                    auth = binding["dispatch_authorization"]
                    expiry = min(now+dispatch_authorization.EXECUTION_TTL,timestamp(auth["owner_expires_at"]),timestamp(auth["review_expires_at"]),
                                 now+self.supervised_deadlines[auth["readiness_id"]]-self.clock(),
                                 now+self.review_deadlines[auth["print_review"]["review_id"]]-self.clock())
                    if now >= expiry: raise ControllerError("dispatch_authorization_expired",409)
                    binding["execution_authorization"] = {"schema_version":1,"readiness_id":auth["readiness_id"],
                        "original_owner_expires_at":auth["owner_expires_at"],"original_review_expires_at":auth["review_expires_at"],
                        "issued_at":utc(now),"execution_expires_at":utc(expiry)}
                self.db.execute("UPDATE job_supervised_print SET dispatched=?,binding=? WHERE job=?",(now,json.dumps(binding),job_id))
            return review

    def cancel_unaccepted_motion(self, raw, *, expected_job_id, expected_session_id, expected_printer_id):
        """Internal operator cancellation of an exact request never accepted here.

        The caller supplies the audited original app request/context. This is
        not a freshness override, resolution of an existing job, or HTTP API.
        Expired/original sessions may be cancelled, but never admitted by this
        method. A terminal UUID tombstone makes any later POST non-dispatchable.
        """
        if type(raw) is not bytes:
            raise ControllerError("invalid_unaccepted_motion_cancellation")
        body = parse_json(raw)
        keys = {"id", "controller_id", "session_id", "kind", "printer_id", "parameters", "motion_review"}
        if set(body) != keys or body.get("kind") not in ("home", "jog"):
            raise ControllerError("invalid_unaccepted_motion_cancellation")
        job_id = identity(body["id"])
        if (job_id != identity(expected_job_id) or identity(body["controller_id"]) != self.controller_id or
                identity(body["session_id"]) != identity(expected_session_id) or
                type(expected_printer_id) is not str or not 1 <= len(expected_printer_id) <= 256 or
                expected_printer_id != expected_printer_id.strip() or
                any(ord(char) < 32 for char in expected_printer_id) or
                body["printer_id"] != expected_printer_id):
            raise ControllerError("unaccepted_motion_identity_mismatch", 409)
        parameters(body["kind"], body["parameters"])
        self._motion_review_reference(body["motion_review"])  # Shape only; grants no freshness/admission.
        body_hash = hashlib.sha256(raw).hexdigest()
        with self.transaction():
            # Do not expire/reconcile unrelated jobs. BEGIN IMMEDIATE serializes
            # this absence check and insert against submit/claims on this ledger.
            if (self.db.execute("SELECT 1 FROM jobs WHERE id=?", (job_id,)).fetchone() is not None or
                    job_id in self.deadlines or job_id in self.claims or any(
                        self.db.execute("SELECT 1 FROM " + table + " WHERE job=?", (job_id,)).fetchone() is not None
                        for table in ("job_motion_bindings", "job_motion_worker_outcomes", "job_motion_resolutions"))):
                raise ControllerError("motion_request_already_recorded", 409)
            now = self.wall()
            self.db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?, 'failed',?,?,?,NULL,?)",
                (job_id, body_hash, body["kind"], expected_printer_id, json.dumps(body["parameters"]),
                 None, now, now, now, "motion_cancelled_before_acceptance"))
            return self._job(self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone())

    def submit(self, raw):
        body = parse_json(raw)
        job_id = identity(body.get("id"))
        body_hash = hashlib.sha256(raw).hexdigest()
        # Reverse LAN fence, read before this service's lock (never nested).
        lan_block = self.lan_print_block() if body.get("kind") in PHYSICAL_START_KINDS else None
        with self.transaction():
            self._expire()
            previous = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
            if previous:
                if previous["body_sha"] != body_hash:
                    raise ControllerError("idempotency_conflict", 409)
                return self._job(previous), False
            if set(body) - {"id", "controller_id", "session_id", "kind", "printer_id", "parameters", "artifact_id", "print_review", "motion_review", "mode", "dispatch_authorization"}:
                raise ControllerError("invalid_job")
            if identity(body.get("controller_id")) != self.controller_id or identity(body.get("session_id")) != self.session_id:
                raise ControllerError("stale_controller_session", 409)
            kind, printer_id = body.get("kind"), body.get("printer_id")
            if kind not in KINDS or not isinstance(printer_id, str) or not 1 <= len(printer_id) <= 256:
                raise ControllerError("invalid_job")
            if kind != "print" and "print_review" in body:
                raise ControllerError("invalid_job")
            if "motion_review" in body and (kind not in ("home", "jog") or self.motion_controls is None):
                raise ControllerError("invalid_job")
            if kind == "set_chamber_light" and set(body) & {"artifact_id", "print_review", "mode", "dispatch_authorization"}:
                raise ControllerError("invalid_job")
            guarded = None
            if {"mode", "dispatch_authorization"} & set(body):
                try:
                    if kind != "print" or body.get("mode") != dispatch_authorization.MODE or "dispatch_authorization" not in body:
                        raise print_review.ReviewInvalid()
                    dispatch_authorization.reference(body["dispatch_authorization"])
                except print_review.ReviewInvalid: raise ControllerError("invalid_dispatch_authorization",400) from None
                guarded = self.dispatch_authorizations.get(body["dispatch_authorization"]["authorization_id"])
                if guarded is None: raise ControllerError("dispatch_authorization_unavailable",409)
            values = body.get("parameters")
            parameters(kind, values)
            artifact_id = identity(body.get("artifact_id")) if body.get("artifact_id") is not None else None
            # A LAN print in flight or unacknowledged blocks every physical start.
            self._lan_print_fence(kind, lan_block)
            supervised = None
            if guarded is not None:
                auth = guarded["dispatch_authorization"]
                if (print_review.canonical(body.get("print_review")) != print_review.canonical(auth["print_review"]) or
                        printer_id != auth["printer_id"] or artifact_id != auth["artifact"]["artifact_id"] or
                        values != {"plate_index":auth["artifact"]["plate_index"],"artifact_sha256":auth["artifact"]["sha256"],
                                   "artifact_byte_count":auth["artifact"]["byte_count"],"project_revision":auth["artifact"]["project_revision"]}):
                    raise ControllerError("print_review_binding_mismatch",409)
                self._guarded_ready(guarded,admission=True,job_id=job_id)
            elif kind == "print" and self.supervised_print:
                supervised = self._supervised_ready(printer_id,body.get("print_review") or {},artifact_id,values)
            elif kind in ("home", "jog") and self.motion_controls is not None:
                self._motion_ready(kind, printer_id, self._motion_status())
            else: self._ready(kind, printer_id)
            if kind in ("prepare_print", "print"):
                self._bound_artifact(artifact_id, values)
            elif artifact_id is not None:
                raise ControllerError("unexpected_artifact")
            review = guarded["review"] if guarded else (supervised["review"] if supervised else (self._review_ready(body.get("print_review"), printer_id, artifact_id, values) if kind == "print" else None))
            motion_record = None
            motion_ttl = None
            if kind in ("home", "jog") and self.motion_controls is not None:
                self._motion_ready(kind, printer_id, self._motion_status())
                admission = {"id": job_id, "kind": kind, "printer_id": printer_id,
                             "parameters": json.loads(json.dumps(values))}
                try:
                    bound = self.motion_controls.context_factory(self, admission)
                except Exception:
                    raise ControllerError("motion_control_unavailable", 409) from None
                bound, issued_deadline = self._reviewed_motion_binding(body.get("motion_review"), bound, admission)
                motion_record = self._motion_binding_record(bound, admission)
                from .motion_control import MAX_AGE
                original_at = timestamp(json.loads(bound.context_json)["observedAt"])
                self._motion_ready(kind, printer_id, self._motion_status(), reviewed_at=original_at)
                motion_ttl = min(MAX_AGE - max(0, self.wall() - original_at),
                                 MAX_AGE - max(0, self.clock() - bound.admitted_uptime),
                                 issued_deadline - self.clock())
                if motion_ttl <= 0:
                    raise ControllerError("motion_control_unavailable", 409)
            if kind in PHYSICAL_START_KINDS and self.model_write_block() is not None:
                raise ControllerError('printer_identity_unavailable', 409)
            now = self.wall()
            ttl = motion_ttl if motion_ttl is not None else QUEUE_TTL
            self.db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?, 'accepted',?,?,?,NULL,NULL)",
                            (job_id, body_hash, kind, printer_id, json.dumps(values), artifact_id, now, now + ttl, now))
            if motion_record is not None:
                self.db.execute("INSERT INTO job_motion_bindings VALUES(?,?,?,?)", (job_id, *motion_record))
            self.deadlines[job_id] = self.clock() + ttl
            if kind == "prepare_print":
                self._preparation_origins[job_id] = (self.controller_id, self.session_id)
                self.print_review_context = None
                self.supervised_print = None
            if supervised:
                self.db.execute("INSERT INTO job_supervised_print VALUES(?,?,?,NULL)",(job_id,supervised["gate"]["readiness_id"],json.dumps(supervised)))
            if guarded:
                self.db.execute("INSERT INTO job_supervised_print VALUES(?,?,?,NULL)",(job_id,guarded["dispatch_authorization"]["readiness_id"],json.dumps(guarded)))
            if review:
                self.db.execute("INSERT INTO job_print_reviews VALUES(?,?,?,?)", (job_id, review["review_id"], review["review_sha256"], now))
            return self._job(self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()), True

    def get_job(self, job_id):
        job_id = identity(job_id)
        with self.transaction():
            self._expire()
            row = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
            if not row:
                raise ControllerError("job_not_found", 404)
            return self._job(row)

    def configure_preparation_reconciliation(self, worker_id, printer_id):
        """Internal qualified adapter only; no HTTP capability enablement."""
        with self.lock:
            if (worker_id, printer_id) != (self.preparation_worker, self.preparation_printer):
                self.reconcile_pending = None
                self.reconcile_claim = None
            self.preparation_worker = worker_id
            self.preparation_printer = printer_id

    def request_reconciliation(self, job_id, raw):
        job_id = identity(job_id)
        body = parse_json(raw)
        if (set(body) != {"controller_id", "session_id", "printer_id"} or
                identity(body.get("controller_id")) != self.controller_id or
                identity(body.get("session_id")) != self.session_id):
            raise ControllerError("stale_controller_session", 409)
        with self.transaction():
            self._expire()
            row = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
            if not row:
                raise ControllerError("job_not_found", 404)
            if row["kind"] != "prepare_print":
                raise ControllerError("reconciliation_not_supported", 409)
            if body["printer_id"] != row["printer"]:
                raise ControllerError("stale_printer_selection", 409)
            if row["state"] == "succeeded":
                return self._job(row), False
            if row["state"] != "uncertain":
                raise ControllerError("job_not_uncertain", 409)
            if not self.preparation_worker:
                raise ControllerError("capability_unavailable", 409)
            if row["printer"] != self.preparation_printer:
                raise ControllerError("stale_printer_selection", 409)
            if self.reconcile_claim and self.clock() >= self.reconcile_claim[2]:
                self.reconcile_claim = None
            if ((self.reconcile_pending and self.reconcile_pending != job_id) or
                    (self.reconcile_claim and self.reconcile_claim[0] != job_id)):
                raise ControllerError("reconciliation_busy", 409)
            if not self.reconcile_claim:
                self.reconcile_pending = job_id
            return self._job(row), True

    def claim_reconciliation(self, worker_id):
        with self.transaction():
            self._expire()
            # Queue a validated inspection of the existing immutable stage even
            # while background Device navigation owns the worker. Claim it only
            # after that navigation finishes. This never requeues import/Print.
            if (self.device_recovery_in_progress or
                    worker_id != self.preparation_worker or not self.reconcile_pending):
                return None
            if self.db.execute("SELECT 1 FROM jobs WHERE state IN ('awaiting_execution','running')").fetchone():
                return None
            job_id, self.reconcile_pending = self.reconcile_pending, None
            row = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
            if row["state"] != "uncertain":
                return None
            token = secrets.token_urlsafe(32)
            self.reconcile_claim = (job_id, token, self.clock() + CLAIM_TTL)
            return {"job": self._job(row), "claim_token": token}

    def _validate_bound_result(self, row, result):
        if result is None:
            return
        if result["evidence"] not in EVIDENCE_FOR_KIND[row["kind"]]:
            raise ControllerError("invalid_worker_result")
        if row["kind"] == "set_chamber_light":
            held = self.db.execute("SELECT binding FROM job_chamber_light WHERE job=?", (row["id"],)).fetchone()
            details = result.get("details")
            expected = {"schema_version", "job_id", "printer_id", "desired_state", "initial_state", "state", "observed_at", "process_id", "window_id", "input_attempted", "outcome", "selected_printer_label_verified", "online_verified"}
            if (not held or not isinstance(details, dict) or set(details) != expected or
                    type(details["schema_version"]) is not int or details["schema_version"] != 1 or
                    details["selected_printer_label_verified"] is not True or details["online_verified"] is not True or
                    type(details["input_attempted"]) is not bool):
                raise ControllerError("invalid_worker_result")
            binding = json.loads(held["binding"])
            if any(details[k] != v or type(details[k]) is not type(v) for k, v in binding.items()):
                raise ControllerError("chamber_light_binding_mismatch", 409)
            if details["outcome"] == "unknown":
                if details["input_attempted"] is not True or details["state"] is not None or details["observed_at"] is not None:
                    raise ControllerError("invalid_worker_result")
            elif (details["state"] != binding["desired_state"] or
                    details["outcome"] != ("already_desired" if details["input_attempted"] is False else "state_observed") or
                    (details["initial_state"] == details["desired_state"]) != (details["input_attempted"] is False) or
                    not -1 <= self.wall() - timestamp(details["observed_at"]) < WORKER_FRESHNESS):
                raise ControllerError("invalid_worker_result")
        stage_evidence = result["evidence"] in PREPARATION_EVIDENCE
        if (row["kind"] == "prepare_print") != stage_evidence:
            raise ControllerError("invalid_worker_result")
        if stage_evidence:
            values = json.loads(row["parameters"])
            details = result.get("details")
            expected = {"artifact_id": row["artifact"], "artifact_sha256": values["artifact_sha256"],
                        "artifact_byte_count": values["artifact_byte_count"], "requested_plate_index": values["plate_index"],
                        "stage_request_id": row["id"], "printer_id": row["printer"], "send_performed": False,
                        "review_presented": result["evidence"] == "print_review_observed"}
            if not isinstance(details, dict) or details != expected or any(type(details[k]) is not type(v) for k, v in expected.items()):
                raise ControllerError("artifact_binding_mismatch", 409)

    def complete_reconciliation(self, job_id, token, result=None):
        with self.transaction():
            claim = self.reconcile_claim
            if (not claim or claim[0] != job_id or self.clock() >= claim[2] or
                    not isinstance(token, str) or not secrets.compare_digest(claim[1], token)):
                raise ControllerError("stale_worker_claim", 409)
            row = self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
            if row["kind"] != "prepare_print" or row["state"] != "uncertain":
                raise ControllerError("invalid_transition", 409)
            if result is not None:
                if not isinstance(result, dict) or set(result) != {"evidence", "details"} or result.get("evidence") not in PREPARATION_EVIDENCE:
                    raise ControllerError("invalid_worker_result")
                self._validate_bound_result(row, result)
                self.db.execute("UPDATE jobs SET state='succeeded',result=?,error=NULL,updated=? WHERE id=?",
                                (json.dumps(result), self.wall(), job_id))
            else:
                self.db.execute("UPDATE jobs SET error='stage_reconciliation_unverified',updated=? WHERE id=?", (self.wall(), job_id))
            self.reconcile_claim = None
            return self._job(self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone())

    def printer_storage_block(self):
        if self.printer_storage is None:
            return None
        try:
            return self.printer_storage.fence_code()
        except Exception:
            return "printer_action_unresolved"

    def lan_print_fence(self, serial_sha256=None):
        """Read-only passthrough of the jobs-ledger physical fence for the LAN
        print ledger (owner decision D4). Returns a 409 code or None; it never
        writes, expires, recovers or reconciles anything.

        Any printer's unresolved uncertain physical start fences (as
        _physical_uncertainty_blocks does per printer). An exact recorded
        resolution receipt (motion resolution for this serial, or a print
        resolution) lifts it, as for this controller's own new prints.
        """
        with self.lock:
            if self.db.execute("SELECT 1 FROM jobs WHERE kind IN (?,?,?,?) AND state IN "
                               "('accepted','awaiting_execution','running')", PHYSICAL_START_KINDS).fetchone():
                return "print_job_in_progress"
            observed = utc(self.wall())
            for row in self.db.execute("SELECT * FROM jobs WHERE state='uncertain' AND kind IN (?,?,?,?)",
                                       PHYSICAL_START_KINDS).fetchall():
                if row["kind"] == "print" and "print_resolution" in self.print_tracking.additions(row):
                    continue
                if serial_sha256 is not None and self._motion_resolution_allows(row, serial_sha256, observed):
                    continue
                return "printer_action_unresolved"
        storage_block = self.printer_storage_block()
        if storage_block is not None:
            return storage_block
        bridge = self.bridge_print
        if bridge is not None and bridge.blocking_job() is not None:
            return "print_job_in_progress"
        return None

    def lan_print_block(self):
        """Reverse LAN fence for this controller's own physical starts and for
        bridge prints: a LAN print that is uploading, sending or sent blocks
        (print_job_in_progress), and so does an uncertain, attention or
        unconfirmed one until the owner acknowledges it there
        (printer_action_unresolved). Returns that code or None.

        Read-only: it never expires, acknowledges or alters LAN rows. It takes
        only the LAN ledger's own lock, so it must be called without this
        service's lock (and without the bridge ledger's lock) held; callers
        read it first and decide under their lock. A ledger that cannot be
        read fences (fails closed)."""
        storage_block = self.printer_storage_block()
        if storage_block is not None:
            return storage_block
        jobs = self.lan_print
        if jobs is None:
            return None
        try:
            code = jobs.fence_code()
        except Exception:
            return "printer_action_unresolved"
        if code is None:
            return None
        return code if code in ("print_job_in_progress", "printer_action_unresolved") else "printer_action_unresolved"

    def lan_print_admission_blocker(self, serial_sha256=None):
        """Explain the same pre-upload fence, without creating any authority."""
        from . import motion_resolution
        code = self.lan_print_fence(serial_sha256)
        if code is None:
            return None
        result = {"code": code}
        if code != "printer_action_unresolved" or serial_sha256 is None:
            return result
        with self.lock:
            for row in self.db.execute("SELECT * FROM jobs WHERE state='uncertain' AND kind IN (?,?,?,?) ORDER BY created,id",
                    PHYSICAL_START_KINDS).fetchall():
                if row["kind"] == "print" and "print_resolution" in self.print_tracking.additions(row):
                    continue
                if self._motion_resolution_allows(row, serial_sha256, utc(self.wall())):
                    continue
                held = self.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (row["id"],)).fetchone()
                try:
                    candidate = motion_resolution.review_candidate(row, held)
                    if candidate["printer_serial_sha256"] == serial_sha256 and self._motion_resolution(row) is None:
                        result["motion_review"] = candidate
                except (ValueError, TypeError, KeyError, AttributeError, OverflowError, ControllerError):
                    pass
                break
        return result

    @staticmethod
    def _lan_print_fence(kind, block):
        if block is not None and kind in PHYSICAL_START_KINDS:
            raise ControllerError(block, 409)

    def lan_print_artifact(self, artifact_id):
        """Read-only record of an uploaded, digest-verified artifact for the LAN
        print ledger: {sha256, byte_count, plates, path}, or None."""
        if self.printer_parent is not None:
            return self.printer_parent.lan_print_artifact(artifact_id)
        try:
            artifact_id = identity(artifact_id)
        except ControllerError:
            return None
        with self.lock:
            row = self.db.execute("SELECT * FROM artifacts WHERE id=?", (artifact_id,)).fetchone()
        if row is None:
            return None
        path = self.artifacts / (row["sha"] + "-" + artifact_id + ".3mf")
        try:
            info = path.lstat()
            plates = json.loads(row["plates"])
        except (OSError, ValueError):
            return None
        if not stat.S_ISREG(info.st_mode) or info.st_size != row["bytes"] or type(plates) is not list:
            return None
        return {"sha256": row["sha"], "byte_count": row["bytes"], "plates": plates, "path": path}

    def artifact_file(self, artifact_id, expected_sha):
        """Path of an uploaded, digest-verified artifact, or None."""
        try:
            artifact_id, expected_sha = identity(artifact_id), sha(expected_sha)
        except ControllerError:
            return None
        with self.lock:
            row = self.db.execute("SELECT * FROM artifacts WHERE id=?", (artifact_id,)).fetchone()
        if row is None or row["sha"] != expected_sha:
            return None
        path = self.artifacts / (expected_sha + "-" + artifact_id + ".3mf")
        return path if path.is_file() and not path.is_symlink() else None

    def upload(self, artifact_id, expected_sha, count, source):
        artifact_id, expected_sha = identity(artifact_id), sha(expected_sha)
        if type(count) is not int or not 1 <= count <= MAX_ARTIFACT:
            raise ControllerError("artifact_size_limit", 413)
        if not self.upload_lock.acquire(blocking=False):
            raise ControllerError("upload_busy", 409)
        temporary = self.artifacts / (".incoming-" + str(uuid.uuid4()))
        try:
            # A repeated upload writes a full temporary too. Reserve it even
            # when its artifact is already present in the immutable ledger.
            with self.storage.reservation(count):
                return self._upload_reserved(artifact_id, expected_sha, count, source, temporary)
        except StorageError as error:
            raise ControllerError(error.code, error.status) from None
        finally:
            self.upload_lock.release()

    def _upload_reserved(self, artifact_id, expected_sha, count, source, temporary):
        try:
            with self.lock:
                previous = self.db.execute("SELECT * FROM artifacts WHERE id=?", (artifact_id,)).fetchone()
                if previous and (previous["sha"] != expected_sha or previous["bytes"] != count):
                    raise ControllerError("artifact_id_conflict", 409)
            fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
            hashed, remaining = hashlib.sha256(), count
            deadline = self.clock() + 300
            with os.fdopen(fd, "wb") as output:
                while remaining:
                    if self.clock() >= deadline:
                        raise ControllerError("upload_deadline", 408)
                    chunk = source.read(min(CHUNK, remaining))
                    if not chunk:
                        raise ControllerError("incomplete_upload")
                    if len(chunk) > remaining:
                        raise ControllerError("upload_length_mismatch")
                    output.write(chunk)
                    hashed.update(chunk)
                    remaining -= len(chunk)
                output.flush()
                os.fsync(output.fileno())
            if hashed.hexdigest() != expected_sha:
                raise ControllerError("artifact_digest_mismatch", 422)
            try:
                plates = validate_archive(temporary, clock=self.clock)
            except ArchiveRejected:
                raise ControllerError("invalid_print_archive", 422) from None
            if not previous:
                target = self.artifacts / (expected_sha + "-" + artifact_id + ".3mf")
                os.chmod(temporary, 0o400)
                try:
                    os.link(temporary, target)  # never replace an existing immutable object
                except FileExistsError:
                    # A crash after durable linking but before the database
                    # commit is recoverable only by verifying the same bytes.
                    existing_fd = os.open(target, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
                    with os.fdopen(existing_fd, "rb") as existing:
                        info = os.fstat(existing.fileno())
                        owned_links = []
                        for candidate in self.artifacts.glob(".incoming-*"):
                            suffix = candidate.name[len(".incoming-"):]
                            if re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", suffix):
                                other = candidate.lstat()
                                if stat.S_ISREG(other.st_mode) and (other.st_dev, other.st_ino) == (info.st_dev, info.st_ino):
                                    owned_links.append(candidate)
                        if (not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o400 or info.st_uid != os.geteuid() or
                                info.st_nlink != 1 + len(owned_links) or info.st_size != count):
                            raise ControllerError("artifact_storage_conflict", 409)
                        check = hashlib.sha256()
                        while True:
                            chunk = existing.read(CHUNK)
                            if not chunk:
                                break
                            check.update(chunk)
                        if check.hexdigest() != expected_sha:
                            raise ControllerError("artifact_storage_conflict", 409)
                        for candidate in owned_links:
                            candidate.unlink()  # verified orphan staging links only, never durable objects
                directory_fd = os.open(self.artifacts, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    os.fsync(directory_fd)
                finally:
                    os.close(directory_fd)
                with self.transaction():
                    self.db.execute("INSERT INTO artifacts VALUES(?,?,?,?,?)", (artifact_id, expected_sha, count, str(target), json.dumps(plates)))
            return {"artifact_id": artifact_id, "sha256": expected_sha, "byte_count": count}, previous is None
        finally:
            if temporary.exists():
                temporary.unlink()

    def claim_next(self, worker_id):
        lan_block = self.lan_print_block()   # read before this service's lock (never nested)
        with self.transaction():
            self._expire()
            if not self.worker or worker_id != self.worker["id"]:
                return None
            if self.reconcile_claim and self.clock() < self.reconcile_claim[2]:
                return None
            if self.db.execute("SELECT 1 FROM jobs WHERE state IN ('awaiting_execution','running')").fetchone():
                return None
            for row in self.db.execute("SELECT * FROM jobs WHERE state='accepted' ORDER BY created,id").fetchall():
                try:
                    if row['kind'] in PHYSICAL_START_KINDS and self.model_write_block() is not None:
                        continue
                    # A queued physical start waits while a LAN print blocks.
                    self._lan_print_fence(row["kind"], lan_block)
                    self._job_ready(row)
                except ControllerError:
                    continue
                token = secrets.token_urlsafe(32)
                self.db.execute("UPDATE jobs SET state='awaiting_execution',updated=? WHERE id=?", (self.wall(), row["id"]))
                self.deadlines.pop(row["id"], None)
                self.claims[row["id"]] = (token, self.clock() + CLAIM_TTL)
                updated = self.db.execute("SELECT * FROM jobs WHERE id=?", (row["id"],)).fetchone()
                artifact = self.db.execute("SELECT path,sha,bytes FROM artifacts WHERE id=?", (row["artifact"],)).fetchone()
                return {"job": self._job(updated), "claim_token": token,
                        "artifact": dict(artifact) if artifact else None}
            return None

    def _claim(self, job_id, token):
        self._expire()
        claim = self.claims.get(job_id)
        if not claim or self.clock() >= claim[1] or not isinstance(token, str) or not secrets.compare_digest(claim[0].encode(), token.encode()):
            raise ControllerError("stale_worker_claim", 409)
        return self.db.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()

    def mark_running(self, job_id, token):
        lan_block = self.lan_print_block()   # read before this service's lock (never nested)
        with self.transaction():
            row = self._claim(job_id, token)
            if row["state"] != "awaiting_execution":
                raise ControllerError("invalid_transition", 409)
            if row["kind"] in PHYSICAL_START_KINDS and self.model_write_block() is not None:
                raise ControllerError("printer_identity_unavailable", 409)
            self._lan_print_fence(row["kind"], lan_block)
            self._job_ready(row)
            self.db.execute("UPDATE jobs SET state='running',updated=? WHERE id=?", (self.wall(), job_id))

    def renew_claim(self, job_id, token):
        with self.transaction():
            self._claim(job_id, token)
            self.claims[job_id] = (token, self.clock() + CLAIM_TTL)

    def complete(self, job_id, token, state, result=None, error=None):
        if state not in ("succeeded", "failed", "uncertain", "delivered"):
            raise ControllerError("invalid_transition", 409)
        if result is not None and (not isinstance(result, dict) or set(result) - {"evidence", "details"} or
                                   result.get("evidence") not in EVIDENCE or len(json.dumps(result).encode()) > 16_384):
            raise ControllerError("invalid_worker_result")
        if state == "succeeded" and result is None:
            raise ControllerError("evidence_required")
        if error is not None and (not isinstance(error, str) or re.fullmatch(r"[a-z][a-z0-9_]{0,63}", error) is None):
            raise ControllerError("invalid_worker_error")
        with self.transaction():
            row = self._claim(job_id, token)
            if state in ("succeeded", "delivered") and row["state"] != "running":
                raise ControllerError("invalid_transition", 409)
            if state == "delivered" and (row["kind"] not in ("home", "jog") or
                    result is None or result.get("evidence") != "motion_requested" or error is not None):
                raise ControllerError("invalid_worker_result", 409)
            if result is not None and result.get("evidence") == "motion_requested":
                # A delivered official control input does not establish movement.
                # Preserve exact delivery evidence. Only unknown/partial input
                # keeps the uncertainty fence; delivered never means movement.
                from .motion_control import MotionError, validate_service_result
                try:
                    binding = self.motion_binding(row["id"])
                    if binding is None:
                        raise MotionError("motion_queued_binding_changed")
                    details = result.get("details")
                    if type(details) is not dict or type(details.get("context")) is not dict:
                        raise MotionError("motion_worker_result_invalid")
                    context = {"homeFlag": None, **details["context"]}
                    if context != json.loads(binding.context_json):
                        raise MotionError("motion_queued_binding_changed")
                    validate_service_result(result, self._job(row), state, expected_serial=binding.serial_sha256)
                except MotionError:
                    raise ControllerError("invalid_worker_result") from None
            # Only a consumed owner-local review and its exact typed same-device
            # task-start proof can establish this supervised print outcome.
            if row["kind"] == "print" and result is not None:
                record = self.db.execute("SELECT binding,dispatched FROM job_supervised_print WHERE job=?",(job_id,)).fetchone()
                try:
                    if not record: raise print_review.ReviewInvalid()
                    binding = json.loads(record["binding"])
                    if binding.get("mode") == dispatch_authorization.MODE:
                        proven = dispatch_authorization.validate_outcome(result,binding,job_id,record["dispatched"],self.wall())
                    else:
                        if record["dispatched"] is None: raise print_review.ReviewInvalid()
                        proven = print_dispatch.validate_outcome(result,binding,job_id,record["dispatched"],self.wall())
                    if proven != state: raise print_review.ReviewInvalid()
                except print_review.ReviewInvalid: raise ControllerError("print_acceptance_unqualified",409) from None
            elif state == "succeeded" and row["kind"] == "print":
                raise ControllerError("print_acceptance_unqualified",409)
            self._validate_bound_result(row, result)
            if row["kind"] == "set_chamber_light" and result is not None:
                if (result["details"]["outcome"] == "unknown") != (state == "uncertain") or state not in ("succeeded", "uncertain"):
                    raise ControllerError("invalid_worker_result")
            self.db.execute("UPDATE jobs SET state=?,result=?,error=?,updated=? WHERE id=?",
                            (state, json.dumps(result) if result else None, error, self.wall(), job_id))
            self.claims.pop(job_id, None)
