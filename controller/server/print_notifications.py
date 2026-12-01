"""Opt-in print notification outbox. No printer commands or automatic activation.

Trusted startup supplies an authenticated status consumer and APNs provider.
Only registration/status belong on the paired HTTP API; observe() is internal.
Provider acceptance is not proof of notification delivery. A lost response or
process exit during a send stays uncertain and is not automatically resent.
"""
from __future__ import annotations

from dataclasses import dataclass
import base64
import hashlib
import json
import math
import os
import re
import stat
import threading
import time
import uuid

from .lan_print import open_private_database

ACTIVE = frozenset({"PREPARE", "RUNNING", "PAUSE"})
TERMINAL = {"FINISH": "finished", "FAILED": "failed"}
KINDS = frozenset({"finished", "failed", "paused", "runout"})
TITLES = {"finished": "Print finished", "failed": "Print failed", "paused": "Print paused", "runout": "Filament ran out"}


class NotificationError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def _require(condition, code="invalid_notification_request"):
    if not condition:
        raise NotificationError(code)


def _uuid(value):
    try:
        return type(value) is str and str(uuid.UUID(value)) == value
    except (ValueError, AttributeError):
        return False


def _hash(value):
    return type(value) is str and re.fullmatch(r"[0-9a-f]{64}", value) is not None


@dataclass(frozen=True)
class PrintObservation:
    """Internal normalized observation from a verified printer subscription.

    job_key must identify one job (strong task IDs or a verified unique upload),
    never a display name alone. receipt age/order is checked by the stream sink.
    No HTTP endpoint accepts this type or the raw fields used to construct it.
    """
    printer_key: str
    job_key: str
    state: str
    runout: bool = False


class NotificationReportSink:
    """One authenticated stream generation, original receipt timestamps only.

    Requires identity and state together. A state-only delta cannot finish an
    older merged job. It waits for the next complete identified status report.
    Startup composes this sink with the existing read-only ReportFrameDecoder;
    this class never opens a printer connection or requests a status report.
    """
    def __init__(self, outbox, *, session_id, serial_sha256, wall=time.time, clock=time.monotonic):
        _require(_uuid(session_id) and _hash(serial_sha256) and outbox.printer_key == serial_sha256,
                 "invalid_notification_configuration")
        self.outbox, self.session, self.serial = outbox, session_id, serial_sha256
        self.wall, self.clock, self.last_sequence = wall, clock, 0
        self.closed, self.last_result = False, "waiting_for_status"
        self.last_wall = self.last_uptime = 0

    def disconnect(self):
        self.closed = True
        self.last_result = "stream_closed"

    def receive(self, payload, receipt):
        from .task_observation import TaskStreamReceipt, _unique_object, _reject_constant, _job_id, _task_id, _text
        if self.closed:
            return False
        if (type(receipt) is not TaskStreamReceipt or receipt.session_id != self.session or receipt.serial_sha256 != self.serial or
                type(receipt.sequence) is not int or receipt.sequence <= self.last_sequence):
            self.disconnect()
            return False
        now, mono = self.wall(), self.clock()
        if (not all(type(x) in (int, float) and math.isfinite(x) for x in (now, mono, receipt.received_at, receipt.received_uptime)) or
                not 0 <= now - receipt.received_at < 15 or not 0 <= mono - receipt.received_uptime < 15 or
                receipt.received_at < self.last_wall or receipt.received_uptime < self.last_uptime):
            self.disconnect()
            return False
        self.last_sequence, self.last_wall, self.last_uptime = receipt.sequence, receipt.received_at, receipt.received_uptime
        try:
            _require(type(payload) is bytes and 0 < len(payload) <= 256 * 1024)
            root = json.loads(payload, object_pairs_hook=_unique_object, parse_constant=_reject_constant)
            report = root.get("print")
            if type(report) is not dict or report.get("command") != "push_status":
                self.last_result = "unrelated_message"
                return False
            _require(type(report.get("msg", 0)) is int and report.get("msg", 0) in (0, 1))
            state = report.get("gcode_state")
            _require(state in ACTIVE | set(TERMINAL) | {"IDLE"})
            filename = _text(report.get("gcode_file"))
            ids = {}
            for key, parser in (("job_id", _job_id), ("task_id", _task_id)):
                if key in report:
                    try: ids[key] = parser(report[key])
                    except ValueError: pass
            # Local tasks often report zero IDs. Only an app-generated UUID
            # filename can substitute; ordinary repeated names cannot.
            unique_upload = re.fullmatch(r"(?:native|studio)-([0-9a-fA-F-]{36})\.gcode\.3mf", filename)
            _require(bool(ids) or (unique_upload is not None and _uuid(unique_upload.group(1).lower())))
            identity = ["job_id", ids["job_id"]] if "job_id" in ids else (["task_id", ids["task_id"]] if "task_id" in ids else ["unique_upload", filename])
            job_key = hashlib.sha256(json.dumps([self.serial, identity, filename], sort_keys=True, separators=(",", ":")).encode()).hexdigest()
            events = self.outbox.observe(PrintObservation(self.serial, job_key, state,
                type(report.get("stg_cur")) is int and report["stg_cur"] == 6))
            self.last_result = "event_recorded" if events else "status_recorded"
            return True
        except (ValueError, TypeError, AttributeError, KeyError):
            self.last_result = "identified_status_required"
            return False


@dataclass(frozen=True)
class PushResult:
    # accepted, rejected, invalid_token, retry_later, uncertain
    state: str
    retry_after: int = 0


class PrintNotifications:
    def __init__(self, path, *, printer_key, provider=None, wall=time.time):
        _require(_hash(printer_key), "invalid_notification_configuration")
        self.printer_key, self.provider, self.wall = printer_key, provider, wall
        self.lock = threading.RLock()
        self.db = open_private_database(path)
        self.db.executescript("""
          CREATE TABLE IF NOT EXISTS push_installations(
            id TEXT PRIMARY KEY, token TEXT NOT NULL, enabled INTEGER NOT NULL, updated REAL NOT NULL);
          CREATE TABLE IF NOT EXISTS push_jobs(
            id TEXT PRIMARY KEY, state TEXT NOT NULL, active INTEGER NOT NULL, terminal INTEGER NOT NULL,
            pause_count INTEGER NOT NULL, runout INTEGER NOT NULL);
          CREATE TABLE IF NOT EXISTS push_events(
            id TEXT PRIMARY KEY, job TEXT NOT NULL, kind TEXT NOT NULL, created REAL NOT NULL);
          CREATE TABLE IF NOT EXISTS push_deliveries(
            event TEXT NOT NULL, installation TEXT NOT NULL, state TEXT NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL DEFAULT 0,
            PRIMARY KEY(event,installation));
        """)
        # A crash after committing the claim may have happened after APNs accepted it.
        self.db.execute("UPDATE push_deliveries SET state='uncertain' WHERE state='sending'")

    def close(self):
        with self.lock:
            self.db.close()

    def status(self):
        # Never disclose device tokens or print names in status/logging.
        with self.lock:
            counts = dict(self.db.execute("SELECT state,count(*) FROM push_deliveries GROUP BY state"))
            return {"configured": self.provider is not None, "delivery_counts": counts,
                    "delivery_proven": False}

    def register(self, installation_id, token, enabled):
        _require(_uuid(installation_id) and type(enabled) is bool)
        _require(type(token) is str and re.fullmatch(r"[0-9a-f]{32,512}", token) is not None and len(token) % 2 == 0)
        with self.lock, self.db:
            old = self.db.execute("SELECT token FROM push_installations WHERE id=?", (installation_id,)).fetchone()
            _require(old is not None or self.db.execute("SELECT count(*) FROM push_installations").fetchone()[0] < 16,
                     "notification_installation_limit")
            self.db.execute("INSERT INTO push_installations VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET token=excluded.token,enabled=excluded.enabled,updated=excluded.updated",
                            (installation_id, token, int(enabled), self.wall()))
            if not enabled or (old is not None and old["token"] != token):
                # Turning alerts off/rotating a token never replays old alerts later.
                self.db.execute("UPDATE push_deliveries SET state='cancelled' WHERE installation=? AND state IN ('pending','retry_later')", (installation_id,))
        return {"installation_id": installation_id, "enabled": enabled, "configured": self.provider is not None}

    def unregister(self, installation_id):
        _require(_uuid(installation_id))
        with self.lock, self.db:
            self.db.execute("UPDATE push_installations SET enabled=0 WHERE id=?", (installation_id,))
            self.db.execute("UPDATE push_deliveries SET state='cancelled' WHERE installation=? AND state IN ('pending','retry_later')", (installation_id,))

    def observe(self, observation):
        """Record transitions only; receiving a report never calls APNs inline."""
        _require(type(observation) is PrintObservation and observation.printer_key == self.printer_key and
                 _hash(observation.job_key) and observation.state in ACTIVE | set(TERMINAL) | {"IDLE"} and
                 type(observation.runout) is bool, "invalid_notification_observation")
        with self.lock:
            self.db.execute("BEGIN IMMEDIATE")
            try:
                row = self.db.execute("SELECT * FROM push_jobs WHERE id=?", (observation.job_key,)).fetchone()
                if row is not None and row["terminal"]:
                    self.db.execute("COMMIT")
                    return []
                active = bool(row and row["active"]) or observation.state in ACTIVE
                terminal = observation.state in TERMINAL
                pauses = row["pause_count"] if row else 0
                kind = None
                if terminal and active:
                    kind = TERMINAL[observation.state]
                elif row and row["active"] and observation.state == "PAUSE":
                    if row["state"] != "PAUSE" or (observation.runout and not row["runout"]):
                        pauses += 1
                        kind = "runout" if observation.runout else "paused"
                self.db.execute("INSERT INTO push_jobs VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET state=excluded.state,active=excluded.active,terminal=excluded.terminal,pause_count=excluded.pause_count,runout=excluded.runout",
                                (observation.job_key, observation.state, int(active), int(terminal), pauses, int(observation.runout)))
                events = []
                if kind:
                    _require(self.db.execute("SELECT count(*) FROM push_events").fetchone()[0] < 10000,
                             "notification_history_limit")
                    key = self.printer_key + ":" + observation.job_key + ":" + kind + ":" + str(pauses if not terminal else 0)
                    event_id = str(uuid.uuid5(uuid.NAMESPACE_URL, key))
                    self.db.execute("INSERT OR IGNORE INTO push_events VALUES(?,?,?,?)", (event_id, observation.job_key, kind, self.wall()))
                    self.db.execute("INSERT OR IGNORE INTO push_deliveries(event,installation,state) SELECT ?,id,'pending' FROM push_installations WHERE enabled=1", (event_id,))
                    events.append(event_id)
                self.db.execute("COMMIT")
                return events
            except BaseException:
                self.db.execute("ROLLBACK")
                raise

    def deliver_pending(self, *, maximum=8):
        """Called by an opted-in scheduler, with a bounded per-turn send count."""
        _require(type(maximum) is int and 1 <= maximum <= 32)
        if self.provider is None:
            return 0
        attempted = 0
        for _ in range(maximum):
            with self.lock:
                now = self.wall()
                _require(type(now) in (int, float) and math.isfinite(now), "invalid_notification_clock")
                # Expired pending alerts are kept as records, never sent hours late.
                self.db.execute("UPDATE push_deliveries SET state='expired' WHERE state IN ('pending','retry_later') AND event IN (SELECT id FROM push_events WHERE created<?)", (now - 300,))
                row = self.db.execute("SELECT d.*,e.kind,e.created,i.token FROM push_deliveries d JOIN push_events e ON e.id=d.event JOIN push_installations i ON i.id=d.installation WHERE d.state IN ('pending','retry_later') AND d.next_attempt<=? AND i.enabled=1 ORDER BY e.created LIMIT 1", (now,)).fetchone()
                if row is None:
                    break
                self.db.execute("UPDATE push_deliveries SET state='sending',attempts=attempts+1 WHERE event=? AND installation=?", (row["event"], row["installation"]))
            # No DB lock across a network request. The committed claim prevents
            # a second delivery loop from taking the same event.
            try:
                result = self.provider.send(row["token"], row["event"], row["kind"], int(row["created"] + 300))
            except Exception:
                result = PushResult("uncertain")
            if type(result) is not PushResult or result.state not in {"accepted", "rejected", "invalid_token", "retry_later", "uncertain"}:
                result = PushResult("uncertain")
            state = result.state
            if state == "retry_later" and row["attempts"] >= 2:
                state = "rejected"
            delay = min(120, max(15, result.retry_after)) if type(result.retry_after) is int else 60
            with self.lock:
                self.db.execute("UPDATE push_deliveries SET state=?,next_attempt=? WHERE event=? AND installation=? AND state='sending'",
                                (state, self.wall() + delay, row["event"], row["installation"]))
                if state == "invalid_token":
                    # A delayed 410 for an old token cannot disable its replacement.
                    self.db.execute("UPDATE push_installations SET enabled=0 WHERE id=? AND token=?", (row["installation"], row["token"]))
            attempted += 1
        return attempted


class APNsProvider:
    """HTTP/2 adapter with injected auth and transport. No credential discovery.

    Apple: Sending notification requests to APNs / Handling notification
    responses from APNs. APNs accepts alerts, but does not confirm display.
    """
    def __init__(self, *, topic, environment, authorization, request):
        _require(type(topic) is str and re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", topic) is not None and
                 environment in {"development", "production"} and callable(authorization) and callable(request),
                 "invalid_apns_configuration")
        self.topic, self.authorization, self.request = topic, authorization, request
        self.host = "api.sandbox.push.apple.com" if environment == "development" else "api.push.apple.com"

    def send(self, token, event_id, kind, expiration):
        _require(_uuid(event_id) and kind in KINDS and re.fullmatch(r"[0-9a-f]{32,512}", token) is not None)
        payload = {"aps": {"alert": {"title": TITLES[kind], "body": "Open Studio for printer details."}, "sound": "default"},
                   "studio_event_id": event_id, "studio_event_kind": kind}
        headers = {"authorization": "bearer " + self.authorization(), "apns-topic": self.topic,
                   "apns-push-type": "alert", "apns-priority": "10", "apns-expiration": str(expiration),
                   "apns-id": event_id, "apns-collapse-id": event_id}
        status, response_headers, body = self.request("https://" + self.host + "/3/device/" + token, headers,
                                                     json.dumps(payload, separators=(",", ":")).encode())
        if status == 200:
            return PushResult("accepted")
        try:
            reason = json.loads(body).get("reason")
        except (ValueError, AttributeError, TypeError):
            reason = None
        if status == 410 or reason in {"BadDeviceToken", "DeviceTokenNotForTopic", "Unregistered"}:
            return PushResult("invalid_token")
        if status in (429, 500, 503):
            retry = response_headers.get("retry-after", "60")
            return PushResult("retry_later", int(retry) if type(retry) is str and retry.isdecimal() else 60)
        return PushResult("rejected")


def http2_request(url, headers, body):
    """Optional runtime dependency; production startup opts in explicitly."""
    _require(re.fullmatch(r"https://api(?:\.sandbox)?\.push\.apple\.com/3/device/[0-9a-f]{32,512}", url) is not None,
             "invalid_apns_destination")
    import httpx
    with httpx.Client(http2=True, timeout=10, follow_redirects=False, trust_env=False) as client:
        response = client.post(url, headers=headers, content=body)
        _require(response.http_version == "HTTP/2", "apns_requires_http2")
        return response.status_code, dict(response.headers), response.content[:4096]


class APNsTokenAuthorization:
    """ES256 provider token, refreshed every 20 minutes; caller supplies signer.

    Configured key material is never returned through setup status or logs.
    The constructor does not read any credential or contact Apple.
    """
    def __init__(self, *, key_id, team_id, sign, wall=time.time):
        _require(all(type(x) is str and re.fullmatch(r"[A-Z0-9]{10}", x) is not None for x in (key_id, team_id)) and callable(sign),
                 "invalid_apns_configuration")
        self.key_id, self.team_id, self.sign, self.wall = key_id, team_id, sign, wall
        self._token, self._issued = None, None
        self._lock = threading.Lock()

    @staticmethod
    def _encoded(value):
        raw = json.dumps(value, separators=(",", ":")).encode() if isinstance(value, dict) else value
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")

    def __call__(self):
        with self._lock:
            now = self.wall()
            _require(type(now) in (int, float) and math.isfinite(now) and now > 0, "invalid_notification_clock")
            issued = int(now)
            if self._token is not None and 0 <= issued - self._issued < 1200:
                return self._token
            unsigned = self._encoded({"alg": "ES256", "kid": self.key_id}) + "." + self._encoded({"iss": self.team_id, "iat": issued})
            signature = self.sign(unsigned.encode("ascii"))
            _require(type(signature) is bytes and len(signature) == 64, "invalid_apns_signature")
            self._token, self._issued = unsigned + "." + self._encoded(signature), issued
            return self._token

    @classmethod
    def from_private_key(cls, path, *, key_id, team_id, wall=time.time):
        """Explicit opt-in configuration path, not Keychain/account discovery."""
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            info = os.fstat(fd)
            _require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1 and
                     stat.S_IMODE(info.st_mode) == 0o600 and 0 < info.st_size <= 16384,
                     "private_apns_key_required")
            raw = os.read(fd, 16385)
        finally:
            os.close(fd)
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import ec, utils
        key = serialization.load_pem_private_key(raw, password=None)
        _require(isinstance(key, ec.EllipticCurvePrivateKey) and isinstance(key.curve, ec.SECP256R1), "apns_requires_es256")
        def sign(value):
            r, s = utils.decode_dss_signature(key.sign(value, ec.ECDSA(hashes.SHA256())))
            return r.to_bytes(32, "big") + s.to_bytes(32, "big")
        return cls(key_id=key_id, team_id=team_id, sign=sign, wall=wall)
