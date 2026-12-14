"""Explicit, bounded printer file operations. No actuation, raw FTP or replay.

The existing authenticated controller route selects only its configured printer.
The helper performs pinned FTPS; this independent FULL/WAL ledger owns durable
intent, entry references, immutable download receipts and ambiguous outcomes.
"""
import hashlib
import json
import os
from pathlib import Path
import stat
import threading
import time
import unicodedata
import uuid

from .lan_print import open_private_database, UUID, SHA256, CODE, LARGE_TRANSFER_HELPER_VERSION, LARGE_HELPERS
from .storage import StorageError

LEGACY_MAX_BYTES = 30 * 1024 * 1024
MAX_BYTES = 1 << 30
MAX_ENTRIES = 256
MAX_RETAINED_DOWNLOAD_BYTES = 2 << 30
ENTRY_LIFETIME = 30 * 60
OPERATION_TIMEOUT = 60 * 60
LEGACY_HELPER_VERSION = "studio-printer-link-1.0.2-storage-20261025"
HELPER_VERSION = LARGE_TRANSFER_HELPER_VERSION
BASE_KEYS = {"operation_id", "controller_id", "session_id", "printer_serial_sha256", "kind"}
IDENTITY_KEYS = {"controller_id", "session_id", "printer_serial_sha256"}
EXTRA_KEYS = {"list": {"directory_entry_id"}, "store_file": {"artifact_id", "artifact_sha256", "artifact_byte_count"},
              "download": {"entry_id"}, "delete": {"entry_id", "download_operation_id"}}
MUTATIONS = {"store_file", "delete"}


class PrinterStorageError(Exception):
    def __init__(self, code, status=409):
        self.code, self.status = code, status
        super().__init__(code)


def require(condition, code="storage_invalid_request", status=400):
    if not condition:
        raise PrinterStorageError(code, status)


def ident(value):
    require(type(value) is str and UUID.fullmatch(value) is not None)
    return value


def digest(value):
    require(type(value) is str and SHA256.fullmatch(value) is not None)
    return value


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)


def component(value):
    return (type(value) is str and 1 <= len(value.encode("utf-8")) <= 255 and value not in (".", "..") and
            value.strip(" ") != "" and not any(c in "/\\" or unicodedata.category(c) in
            ("Cc", "Cf", "Zl", "Zp", "Cs") for c in value))


def path_components(value):
    require(type(value) is list and len(value) <= 16 and all(component(c) for c in value) and
            len("/".join(value).encode("utf-8")) <= 1024)
    return value


def validate_request(value):
    require(type(value) is dict and type(value.get("kind")) is str and value["kind"] in EXTRA_KEYS)
    kind = value["kind"]
    require(set(value) == BASE_KEYS | EXTRA_KEYS[kind])
    for key in ("operation_id", "controller_id", "session_id"):
        ident(value[key])
    digest(value["printer_serial_sha256"])
    if kind == "store_file":
        ident(value["artifact_id"]); digest(value["artifact_sha256"])
        require(type(value["artifact_byte_count"]) is int and value["artifact_byte_count"] > 0)
        require(value["artifact_byte_count"] <= MAX_BYTES, "storage_file_too_large", 409)
    elif kind == "list":
        if value["directory_entry_id"] is not None: ident(value["directory_entry_id"])
    else:
        ident(value["entry_id"])
        if kind == "delete": ident(value["download_operation_id"])
    return json.loads(canonical(value))


class PrinterStorageOperations:
    _open_database = staticmethod(open_private_database)

    def __init__(self, path, link, *, enabled, artifact_lookup, artifacts_root, controller_id, session_id,
                 printer_serial_sha256, fence=None, wall=time.time, storage_budget=None, mutation_fence=None):
        self.link, self.enabled = link, enabled is True and link is not None
        self.artifact_lookup, self.fence, self.wall = artifact_lookup, fence, wall
        self.mutation_fence = mutation_fence
        self.storage_budget = storage_budget
        self.claim_operation = None
        self.operation_grants = {}
        self.allocations = {}
        self.verified_downloads = {}
        self.inflight = set()
        self.controller_id, self.session_id = ident(controller_id), ident(session_id)
        self.printer_sha = printer_serial_sha256
        if self.printer_sha is not None: digest(self.printer_sha)
        self.root = Path(artifacts_root).resolve(strict=True)
        require(self.root.is_dir(), "storage_configuration_invalid", 500)
        self.lock = threading.RLock()
        self.db = self._open_database(path)
        self.db.execute("""CREATE TABLE IF NOT EXISTS printer_storage_operations (
            id TEXT PRIMARY KEY, controller_id TEXT NOT NULL, session_id TEXT NOT NULL, printer_sha TEXT NOT NULL,
            kind TEXT NOT NULL, request_json TEXT NOT NULL, state TEXT NOT NULL, generation INTEGER,
            error TEXT, result_json TEXT, acknowledged INTEGER NOT NULL DEFAULT 0, created REAL NOT NULL, updated REAL NOT NULL)""")
        self.db.execute("""CREATE TABLE IF NOT EXISTS printer_storage_entries (
            id TEXT PRIMARY KEY, controller_id TEXT NOT NULL, session_id TEXT NOT NULL, printer_sha TEXT NOT NULL,
            metadata_json TEXT NOT NULL, created REAL NOT NULL)""")
        self.db.execute("UPDATE printer_storage_operations SET state=CASE WHEN kind IN ('store_file','delete') THEN 'uncertain' ELSE 'failed' END, "
                        "error='storage_controller_restarted', updated=? WHERE state='running'", (self.wall(),))

    def close(self):
        # Trusted lifecycle closes only after the helper has stopped.
        with self.lock:
            for operation_id in list(self.allocations): self._release(operation_id)
            self.db.close()

    def _reserve(self, operation_id, size):
        if self.storage_budget is None: return  # fake adapter fixtures only
        allocation = self.storage_budget.reservation(size)
        try: allocation.__enter__()
        except StorageError as error: raise PrinterStorageError(error.code, error.status) from None
        self.allocations[operation_id] = allocation

    def operation_authorized(self, identifier):
        with self.lock:
            if identifier not in self.inflight:
                return False
            grant = self.operation_grants.get(identifier)
        return grant is None or grant()

    def _release(self, operation_id):
        self.operation_grants.pop(operation_id, None)
        self.inflight.discard(operation_id)
        allocation = self.allocations.pop(operation_id, None)
        if allocation is not None: allocation.__exit__(None, None, None)

    def _row(self, operation_id):
        return self.db.execute("SELECT * FROM printer_storage_operations WHERE id=?", (operation_id,)).fetchone()

    def _expire(self):
        self.db.execute("UPDATE printer_storage_operations SET state=CASE WHEN kind IN ('store_file','delete') THEN 'uncertain' ELSE 'failed' END, "
                        "error='storage_timeout', updated=? WHERE state='running' AND created<?", (self.wall(), self.wall() - OPERATION_TIMEOUT))

    def _same_printer(self, row):
        require(row["controller_id"] == self.controller_id and row["printer_sha"] == self.printer_sha,
                "storage_printer_changed", 409)

    def _public(self, row):
        self._same_printer(row)
        return {"operation_id": row["id"], "controller_id": row["controller_id"], "session_id": row["session_id"],
                "printer_serial_sha256": row["printer_sha"], "kind": row["kind"], "state": row["state"], "error": row["error"],
                "created_at": row["created"], "updated_at": row["updated"], "acknowledged": bool(row["acknowledged"]),
                "result": None if row["result_json"] is None else json.loads(row["result_json"])}

    def _identity(self, body):
        require(type(body) is dict and set(body) == IDENTITY_KEYS)
        ident(body["controller_id"]); ident(body["session_id"]); digest(body["printer_serial_sha256"])
        require(body == {"controller_id": self.controller_id, "session_id": self.session_id, "printer_serial_sha256": self.printer_sha},
                "storage_controller_changed", 409)

    def _existing(self, request):
        row = self._row(request["operation_id"])
        if row is None: return None
        self._same_printer(row)
        require(row["state"] != "voided", "operation_voided", 409)
        require(row["request_json"] == canonical(request), "operation_id_conflict", 409)
        return self._public(row)

    def get(self, operation_id):
        with self.lock:
            self._expire(); row = self._row(ident(operation_id))
            require(row is not None, "not_found", 404)
            require(row["state"] != "voided", "operation_voided", 404)
            return self._public(row)

    def fence_code(self):
        # Read-only for cross-ledger callers; never nest service/ledger locks.
        with self.lock:
            active = self.db.execute("SELECT 1 FROM printer_storage_operations WHERE state='running' LIMIT 1").fetchone()
            held_allocation = bool(self.inflight)
        return "print_job_in_progress" if active is not None or held_allocation else None

    def _supports_storage(self):
        if not self.enabled: return False
        try: return self.link.snapshot().get("version") in (LEGACY_HELPER_VERSION, *LARGE_HELPERS)
        except (AttributeError, TypeError, ValueError): return False

    def maximum_bytes(self):
        try: return MAX_BYTES if self.link.snapshot().get("version") in LARGE_HELPERS else LEGACY_MAX_BYTES
        except (AttributeError, TypeError, ValueError): return LEGACY_MAX_BYTES

    def status(self):
        with self.lock:
            self._expire()
            active = self.db.execute("SELECT * FROM printer_storage_operations WHERE state!='voided' ORDER BY created DESC LIMIT 1").fetchone()
            blocking = self.db.execute("SELECT id FROM printer_storage_operations WHERE state='running' OR "
                                       "(state='uncertain' AND acknowledged=0) ORDER BY created LIMIT 1").fetchone()
            public = self._public(active) if active is not None and active["printer_sha"] == self.printer_sha else None
            blocked_id = blocking["id"] if blocking else next(iter(self.inflight), None)
        supported = self._supports_storage()
        return {"schema_version": 1, "enabled": supported, "helper": self.link.helper_state() if self.enabled else "unavailable",
                "printer_serial_sha256": self.printer_sha, "max_store_bytes": self.maximum_bytes(), "max_download_bytes": self.maximum_bytes(),
                "max_listing_entries": MAX_ENTRIES, "blocking_operation_id": blocked_id, "active": public}

    def _entry(self, entry_id, *, kind):
        row = self.db.execute("SELECT * FROM printer_storage_entries WHERE id=?", (entry_id,)).fetchone()
        require(row is not None, "storage_entry_expired", 409)
        require(row["controller_id"] == self.controller_id and row["session_id"] == self.session_id and row["printer_sha"] == self.printer_sha,
                "storage_entry_changed", 409)
        require(0 <= self.wall() - row["created"] <= ENTRY_LIFETIME, "storage_entry_expired", 409)
        entry = json.loads(row["metadata_json"])
        entry.pop("listing_operation_id", None)
        require(entry["kind"] == kind, "storage_entry_kind_unsupported", 409)
        if kind == "file":
            require(entry["size"] is not None, "storage_file_size_unknown", 409)
            require(0 <= entry["size"] <= self.maximum_bytes(), "storage_file_too_large", 409)
        return entry

    def _download_path(self, operation_id):
        return self.root / ("storage-download-" + ident(operation_id) + ".bin")

    def _capacity(self, additional):
        # No automatic deletion of retained downloads or histories. Cap the
        # private cache, including orphaned outcomes, before reserving one file.
        size = 0
        for path in self.root.glob("storage-download-*.bin"):
            info = self._cached_file_info(path)
            size += info.st_size
        require(size + additional <= MAX_RETAINED_DOWNLOAD_BYTES, "storage_download_cache_full", 409)

    def submit(self, raw, *, authorized=None):
        request = validate_request(raw)
        if authorized is not None:
            authorized.require("storage", request["operation_id"], creating=True)
            prior = request.get("download_operation_id")
            if prior is not None:
                require(authorized.owns("storage", prior), "storage_entry_changed", 409)
            entry_id = request.get("entry_id") or request.get("directory_entry_id")
            if entry_id is not None:
                with self.lock:
                    row = self.db.execute("SELECT metadata_json FROM printer_storage_entries WHERE id=?", (entry_id,)).fetchone()
                source = row and json.loads(row[0]).get("listing_operation_id")
                require(source and authorized.owns("storage", source), "storage_entry_changed", 409)
        with self.lock:
            self._expire(); existing = self._existing(request)
        if existing is not None:
            require(authorized is None or authorized.owns("storage", request["operation_id"]),
                    "storage_printer_changed", 409)
            return existing, False
        self._identity({key: request[key] for key in IDENTITY_KEYS})
        if authorized is not None:
            require(authorized(), "storage_printer_changed", 409)
        if self.claim_operation is not None:
            self.claim_operation("storage", request["operation_id"], authorized)
        if request["kind"] in MUTATIONS and self.mutation_fence is not None:
            require(self.mutation_fence() is None, "printer_identity_unavailable", 409)
        require(self.enabled, "storage_disabled", 409)
        require(self._supports_storage(), "storage_helper_unsupported", 409)
        generation = self.link.ready_generation()
        require(type(generation) is int, "storage_helper_unavailable", 409)
        fenced = self.fence() if self.fence else None
        require(fenced is None, fenced or "storage_busy", 409)
        artifact = self.artifact_lookup(request["artifact_id"]) if request["kind"] == "store_file" else None
        with self.lock:
            self._expire(); existing = self._existing(request)
            if existing is not None: return existing, False
            require(self.db.execute("SELECT 1 FROM printer_storage_operations WHERE state='running' LIMIT 1").fetchone() is None,
                    "storage_busy", 409)
            if request["kind"] in MUTATIONS:
                require(self.db.execute("SELECT 1 FROM printer_storage_operations WHERE state='uncertain' AND acknowledged=0 LIMIT 1").fetchone() is None,
                        "storage_outcome_unresolved", 409)
            require(not self.inflight, "storage_busy", 409)
            command = {"cmd": "storage", "operation_id": request["operation_id"], "kind": request["kind"], "printer_serial_sha256": self.printer_sha}
            kind = request["kind"]
            if kind == "store_file":
                require(request["artifact_byte_count"] <= self.maximum_bytes(), "storage_file_too_large", 409)
                require(artifact is not None and artifact["sha256"] == request["artifact_sha256"] and artifact["byte_count"] == request["artifact_byte_count"],
                        "storage_artifact_changed", 409)
                command.update(artifact_path=str(artifact["path"]), artifact_sha256=request["artifact_sha256"], artifact_byte_count=request["artifact_byte_count"])
            elif kind == "list":
                entry_id = request["directory_entry_id"]
                command["path_components"] = [] if entry_id is None else self._entry(entry_id, kind="directory")["path_components"]
            else:
                entry = self._entry(request["entry_id"], kind="file")
                command["entry"] = entry
                if kind == "download":
                    self._capacity(entry["size"]); command["destination"] = str(self._download_path(request["operation_id"]))
                else:
                    prior = self._row(request["download_operation_id"])
                    require(prior is not None and prior["kind"] == "download" and prior["state"] == "completed", "storage_download_required", 409)
                    self._same_printer(prior)
                    require(json.loads(prior["request_json"])["entry_id"] == request["entry_id"], "storage_entry_changed", 409)
                    file = json.loads(prior["result_json"])["file"]
                    command.update(expected_sha256=file["sha256"], expected_byte_count=file["size"])
            if kind in ("download", "delete"): self._reserve(request["operation_id"], entry["size"])
            now = self.wall()
            try:
                self.db.execute("INSERT INTO printer_storage_operations (id,controller_id,session_id,printer_sha,kind,request_json,state,generation,created,updated) "
                                "VALUES (?,?,?,?,?,?,'running',?,?,?)", (request["operation_id"], self.controller_id, self.session_id, self.printer_sha,
                                kind, canonical(request), generation, now, now))
            except Exception:
                self._release(request["operation_id"]); raise
            self.inflight.add(request["operation_id"])
            if authorized is not None:
                self.operation_grants[request["operation_id"]] = authorized
        # Durable before the one helper write; uncertain if even a partial line
        # may have left. A returned duplicate never reaches this point.
        if (authorized is not None and not authorized() or
                request["kind"] in MUTATIONS and self.mutation_fence is not None and self.mutation_fence() is not None):
            with self.lock:
                self.db.execute("UPDATE printer_storage_operations SET state='failed', error='printer_identity_unavailable', updated=? WHERE id=? AND state='running'", (self.wall(), request["operation_id"]))
                self._release(request["operation_id"])
            return self.get(request["operation_id"]), True
        try: sent = self.link.send(command, generation=generation)
        except Exception: sent = False
        if not sent:
            with self.lock: self._settle(request["operation_id"], "storage_helper_write_failed")
        return self.get(request["operation_id"]), True

    def _settle(self, operation_id, error):
        self.db.execute("UPDATE printer_storage_operations SET state=CASE WHEN kind IN ('store_file','delete') THEN 'uncertain' ELSE 'failed' END, "
                        "error=?, updated=? WHERE id=? AND state='running'", (error, self.wall(), operation_id))

    def helper_stopped(self, generation):
        with self.lock:
            for row in self.db.execute("SELECT id FROM printer_storage_operations WHERE generation=?", (generation,)).fetchall():
                self._settle(row["id"], "storage_helper_stopped"); self._release(row["id"])

    @staticmethod
    def _cached_file_info(path):
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid(), "storage_download_cache_invalid", 409)
        return info

    @staticmethod
    def _open_download_file(path, *, mode):
        descriptor = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
        file = os.fdopen(descriptor, "rb")
        try:
            info = os.fstat(descriptor)
            require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == mode and
                    info.st_nlink == 1, "storage_download_changed", 409)
            return file
        except BaseException:
            file.close()
            raise

    @staticmethod
    def _seal_download(file):
        os.fchmod(file.fileno(), 0o400)

    def _open_verified(self, operation_id, expected, *, mode):
        path = self._download_path(operation_id)
        file = self._open_download_file(path, mode=mode)
        try:
            descriptor = file.fileno()
            before = os.fstat(descriptor)
            require(before.st_size == expected["size"] <= MAX_BYTES, "storage_download_changed", 409)
            stamp = (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns, expected["sha256"])
            # Immutable range reads need not re-hash a GiB for every MiB. Any
            # inode/size/mtime/ctime change invalidates this in-process cache.
            if mode != 0o400 or self.verified_downloads.get(operation_id) != stamp:
                checksum = hashlib.sha256(); count = 0
                for chunk in iter(lambda: file.read(65536), b""):
                    count += len(chunk); require(count <= MAX_BYTES, "storage_file_too_large", 409); checksum.update(chunk)
                after = os.fstat(descriptor)
                require(count == before.st_size and checksum.hexdigest() == expected["sha256"] and
                        (before.st_mtime_ns, before.st_ctime_ns, before.st_size) ==
                        (after.st_mtime_ns, after.st_ctime_ns, after.st_size), "storage_download_changed", 409)
                if mode == 0o400:
                    if len(self.verified_downloads) >= 256: self.verified_downloads.clear()
                    self.verified_downloads[operation_id] = stamp
            file.seek(0); return file
        except Exception:
            file.close(); raise

    def _completed(self, row, result):
        request = json.loads(row["request_json"]); kind = row["kind"]
        require(type(result) is dict)
        if kind == "list":
            require(set(result) == {"directory", "entries", "mode", "skipped_lines"})
            directory = path_components(result["directory"])
            expected = [] if request["directory_entry_id"] is None else self._entry(request["directory_entry_id"], kind="directory")["path_components"]
            require(directory == expected and result["mode"] in ("mlsd", "list", "nlst"))
            require(type(result["entries"]) is list and len(result["entries"]) <= MAX_ENTRIES)
            require(type(result["skipped_lines"]) is int and 0 <= result["skipped_lines"] <= 100000)
            entries, pending, names = [], [], set()
            for entry in result["entries"]:
                require(type(entry) is dict and set(entry) == {"name", "kind", "size", "modified_ms"} and component(entry["name"]))
                require(entry["name"] not in names and entry["kind"] in ("file", "directory", "unknown")); names.add(entry["name"])
                require(entry["size"] is None or type(entry["size"]) is int and 0 <= entry["size"] <= 2**63 - 1)
                require(entry["modified_ms"] is None or type(entry["modified_ms"]) is int and 0 <= entry["modified_ms"] <= 2**53 - 1)
                metadata = {"path_components": path_components(directory + [entry["name"]]), "kind": entry["kind"],
                            "size": entry["size"], "modified_ms": entry["modified_ms"]}
                if row["id"] in self.operation_grants:
                    metadata["listing_operation_id"] = row["id"]
                entry_id = str(uuid.uuid4()); pending.append((entry_id, self.controller_id, self.session_id, self.printer_sha, canonical(metadata), self.wall()))
                entries.append({"entry_id": entry_id, **entry})
            for values in pending: self.db.execute("INSERT INTO printer_storage_entries VALUES (?,?,?,?,?,?)", values)
            return {**result, "entries": entries}
        if kind == "store_file":
            require(set(result) == {"filename"} and type(result["filename"]) is str)
            filename = result["filename"]
            require(filename.startswith("native-") and filename.endswith(".gcode.3mf") and UUID.fullmatch(filename[7:-10]) is not None)
            return {"file": {"path": filename, "filename": filename, "sha256": request["artifact_sha256"], "size": request["artifact_byte_count"]}}
        entry = self._entry(request["entry_id"], kind="file")
        require(set(result) == {"sha256", "size"} and type(result["size"]) is int and 0 <= result["size"] <= MAX_BYTES)
        digest(result["sha256"]); require(result["size"] == entry["size"])
        file = {"path": "/".join(entry["path_components"]), "filename": entry["path_components"][-1], **result}
        if kind == "download":
            with self._open_verified(row["id"], file, mode=0o600) as handle:
                self._seal_download(handle)
            return {"file": file}
        prior = self._row(request["download_operation_id"])
        expected = json.loads(prior["result_json"])["file"]
        require(file == expected)
        return {"file": file, "deleted": True}

    def handle_event(self, event, generation=None):
        if type(event) is not dict or event.get("event") != "storage_result": return
        operation_id = event.get("operation_id")
        if type(operation_id) is not str or UUID.fullmatch(operation_id) is None: return
        with self.lock:
            self._expire(); row = self._row(operation_id)
            if row is None or generation != row["generation"]: return
            outcome = event.get("outcome")
            if outcome not in ("completed", "failed", "uncertain"): return
            # A final helper event releases resource ownership even after a
            # watchdog settled the UI outcome. It never restores that outcome.
            if row["state"] != "running":
                self._release(operation_id); return
            error, result = event.get("error"), None
            if outcome == "completed":
                try: result = self._completed(row, event.get("result"))
                except Exception:
                    # Do not turn an incompletely validated mutation into proof
                    # that it failed before writing; its effect remains unknown.
                    self._settle(operation_id, "storage_invalid_helper_result"); self._release(operation_id); return
                error = None
            else:
                if type(error) is not str or CODE.fullmatch(error) is None: error = "storage_failed"
                if outcome == "uncertain" and row["kind"] not in MUTATIONS: outcome = "failed"
            self.db.execute("UPDATE printer_storage_operations SET state=?,error=?,result_json=?,updated=? WHERE id=? AND state='running'",
                            (outcome, error, None if result is None else canonical(result), self.wall(), operation_id))
            self._release(operation_id)

    def content(self, operation_id):
        operation = self.get(operation_id)
        require(operation["kind"] == "download" and operation["state"] == "completed", "storage_download_unavailable", 409)
        expected = operation["result"]["file"]
        try: handle = self._open_verified(operation_id, expected, mode=0o400)
        except (OSError, ValueError): raise PrinterStorageError("storage_download_unavailable", 409) from None
        return handle, expected

    def acknowledge(self, operation_id, body):
        self._identity(body)
        with self.lock:
            row = self._row(ident(operation_id)); require(row is not None, "not_found", 404); self._same_printer(row)
            require(row["state"] == "uncertain", "storage_acknowledgment_unavailable", 409)
            self.db.execute("UPDATE printer_storage_operations SET acknowledged=1,updated=? WHERE id=?", (self.wall(), operation_id))
            return self._public(self._row(operation_id))

    def void(self, operation_id, body, *, authorized=None):
        self._identity(body); ident(operation_id)
        if self.claim_operation is not None:
            self.claim_operation("storage", operation_id, authorized)
        with self.lock:
            row = self._row(operation_id)
            if row is not None:
                self._same_printer(row)
                return {"operation_id": operation_id, "voided": row["state"] == "voided", "operation": None if row["state"] == "voided" else self._public(row)}
            now = self.wall()
            self.db.execute("INSERT INTO printer_storage_operations (id,controller_id,session_id,printer_sha,kind,request_json,state,created,updated) "
                            "VALUES (?,?,?,?,'void','{}','voided',?,?)", (operation_id, self.controller_id, self.session_id, self.printer_sha, now, now))
            return {"operation_id": operation_id, "voided": True, "operation": None}
