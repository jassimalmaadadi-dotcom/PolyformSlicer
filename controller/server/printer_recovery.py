"""Local operator checks for abandoned secondary ledgers. No printer commands."""
from contextlib import ExitStack
import os
from pathlib import Path
import re
import sqlite3
import stat
import time
import uuid

from controller import further_printers as fleet


def _private(path, directory=False):
    if path.resolve(strict=True) != path:
        raise ValueError("unsafe_printer_history")
    if os.name == "nt":
        from controller.windows.vault import file_info
        file_info(path, directory=directory)
        return
    info = path.lstat()
    if (info.st_uid != os.geteuid() or
            (directory and (not stat.S_ISDIR(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o700)) or
            (not directory and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or
                                stat.S_IMODE(info.st_mode) != 0o600))):
        raise ValueError("unsafe_printer_history")


def history_directory(root, key):
    if not re.fullmatch(r"[0-9a-f]{64}", key):
        raise ValueError("invalid_printer_history")
    directory = Path(root) / ("printer-" + key)
    if not os.path.lexists(directory):
        return None
    _private(directory, True)
    for name in ("lan-prints.sqlite3", "printer-storage.sqlite3"):
        _private(directory / name)
        for suffix in ("-wal", "-shm", "-journal"):
            path = directory / (name + suffix)
            if os.path.lexists(path):
                _private(path)
    return directory


def promotion_blocked(root, key):
    """Check once before switching and again with the old services stopped."""
    try:
        folder = history_directory(root, key)
        if folder is None:
            return False
        with ExitStack() as stack:
            def ledger(name):
                db = sqlite3.connect((folder / name).as_uri() + "?mode=ro", uri=True, timeout=0)
                stack.callback(db.close)
                db.execute("PRAGMA trusted_schema=OFF")
                return db
            jobs = ledger("lan-prints.sqlite3")
            storage = ledger("printer-storage.sqlite3")
            if jobs.execute("""SELECT 1 FROM lan_print_jobs WHERE state IN ('uploading','sending','sent')
                OR (state IN ('uncertain','attention','unconfirmed') AND acknowledged=0) LIMIT 1""").fetchone():
                return True
            if storage.execute("""SELECT 1 FROM printer_storage_operations WHERE state='running'
                OR (state='uncertain' AND acknowledged=0) LIMIT 1""").fetchone():
                return True
            if not jobs.execute("SELECT 1 FROM lan_print_jobs WHERE state='printing' LIMIT 1").fetchone():
                return False
            return jobs.execute("""SELECT 1 FROM lan_print_jobs AS j WHERE state='printing' AND NOT EXISTS
                (SELECT 1 FROM secondary_print_terminal AS s WHERE s.job_id=j.job_id
                 AND typeof(s.observed_at) IN ('integer','real') AND typeof(j.updated_at) IN ('integer','real')
                 AND j.updated_at>0 AND s.observed_at>j.updated_at AND s.observed_at<=?) LIMIT 1""",
                                (time.time(),)).fetchone() is not None
    except (OSError, sqlite3.Error, ValueError):
        return True


class PromotedHistory:
    """A previously promoted printer may have old holds. Open no helper."""
    def __init__(self, parent, folder, key):
        self.selected = parent.printer_fleet.primary
        self.parent = parent
        args = dict(enabled=False, controller_id=parent.controller_id, session_id=parent.session_id,
                    printer_serial_sha256=key, artifact_lookup=None)
        with ExitStack() as stack:
            self.lan_print = type(parent.lan_print)(folder / "lan-prints.sqlite3", None, **args)
            stack.callback(self.lan_print.close)
            self.lan_print.enable_secondary_history()
            self.printer_storage = type(parent.printer_storage)(folder / "printer-storage.sqlite3", None,
                                                                artifacts_root=parent.artifacts, **args)
            stack.callback(self.printer_storage.close)
            self.lifetime = stack.pop_all()

    def blocked(self):
        return bool(self.lan_print.fence_code() or self.lan_print.awaiting_secondary_terminal()
                    or self.printer_storage.status()["blocking_operation_id"])


class DesktopRecovery:
    """One-use desktop receipt for an exact existing hold after inspecting the printer.

    Requests never enter the mobile API. A receipt cannot change ownership,
    submit an operation, mark it successful or clear another job.
    """
    def __init__(self, contexts):
        self.contexts = contexts
        self.parent = contexts.parent
        self.offers = {}
        self.resolved = None
        self.private = None

    def _pending(self, key, child, service):
        if service.current_printer_state(key) not in ("idle", "finished", "failed"):
            return
        with service.lock:
            sink = getattr(service, "_native_model_sink", None)
            receipt = getattr(sink, "terminal_receipt", None)
            if (receipt is None or sink.closed or sink.expected_sha != key or sink.session != receipt.session_id
                    or not 0 <= service.clock() - receipt.received_uptime < 30
                    or not 0 <= service.wall() - receipt.received_at < 30):
                return
        if child is not self.contexts.promoted and self.contexts.available().get(key) != child.selected:
            return
        jobs, files = child.lan_print, child.printer_storage
        if jobs.fence_code() == "print_job_in_progress" or files.fence_code():
            return
        if service.lan_print.link.ready_generation() is None:
            return
        with jobs.lock:
            pending = jobs.db.execute("""SELECT job_id, state, updated_at FROM lan_print_jobs
                WHERE acknowledged=0 AND go_issued=1 AND state IN ('uncertain','attention','unconfirmed')""").fetchall()
        with files.lock:
            storage = files.db.execute("""SELECT id, state, updated FROM printer_storage_operations
                WHERE acknowledged=0 AND state='uncertain' AND kind IN ('store_file','delete')""").fetchall()
        for kind, rows in (("print", pending), ("storage", storage)):
            for identifier, state, updated in rows:
                if not 0 < updated < receipt.received_at:
                    continue
                with self.parent.lock:
                    owner = self.parent.db.execute("""SELECT owner FROM printer_operation_owners
                        WHERE kind=? AND id=? AND printer=? AND ledger='secondary'""", (kind, identifier, key)).fetchone()
                if not owner or not owner[0] or self.parent.printer_fleet.owner_present(owner[0]):
                    continue
                binding = (key, kind, identifier, state, updated, sink.session, child.selected.get("credential_revision"))
                yield binding, dict(printer_id=key, printer_host=child.selected["host"], printer_name=child.selected["name"],
                                    kind=kind, operation_id=identifier, state=state), child

    def choices(self):
        with self.contexts.lock:
            if self.contexts.closed:
                return []
            subjects = [(key, child, child) for key, child in self.contexts.children.items()]
            if self.contexts.promoted:
                subjects.append((self.contexts.promoted.selected["id"], self.contexts.promoted, self.parent))
            offers, now = {}, self.parent.clock()
            for key, child, service in subjects:
                for binding, item, subject in self._pending(key, child, service):
                    issued, nonce, *_ = self.offers.get(binding, (now, None))
                    if nonce is None or not 0 <= now - issued < 120:
                        issued, nonce = now, str(uuid.uuid4())
                    offers[binding] = (issued, nonce, dict(item, challenge=nonce), subject)
            self.offers = offers
            return [dict(row) for _, _, row, _ in offers.values()]

    def resolve(self, item):
        with self.contexts.lock:
            if type(item) is not dict or item not in self.choices():
                return False
            binding = next(k for k, value in self.offers.items() if value[2] == item)
            _, _, row, subject = self.offers.pop(binding)
            if row["kind"] == "print":
                subject.lan_print.acknowledge(row["operation_id"], {"checked": True})
            else:
                subject.printer_storage.acknowledge(row["operation_id"], dict(
                    controller_id=self.parent.controller_id, session_id=self.parent.session_id,
                    printer_serial_sha256=row["printer_id"]))
            self.resolved = row["challenge"]
            return True

    def refresh_mac(self):
        if self.private is None:
            return
        with self.contexts.lock:
            pending = self.private / "print-recovery-request.json"
            files = [p.name[8:] for p in self.parent.root.glob("printer-*")
                     if re.fullmatch("printer-[0-9a-f]{64}", p.name)]
            request = fleet._read_private_json(pending)
            if request is not fleet._MISSING:
                # The desktop creates this private file exclusively, never overwriting a pending check.
                age = self.parent.wall() - pending.lstat().st_mtime
                pending.unlink()
                if not 0 <= age < 30:
                    request = None
            elif not files:
                return  # A primary-only installation needs no operator exchange.
            if (type(request) is dict and set(request) == {"schema_version","session_id","scope","operation","checked"}
                    and type(request["schema_version"]) is int and request["schema_version"] == 1
                    and request["scope"] == self.contexts.scope and request["session_id"] == self.parent.session_id
                    and request["checked"] is True and type(request["operation"]) is dict
                    and request["operation"].get("challenge") != self.resolved):
                self.resolve(request["operation"])
            blocked = [key for key in files if promotion_blocked(self.parent.root, key)]
            fleet._write_private_json(self.private / "print-recovery.json", dict(
                schema_version=1, scope=self.contexts.scope, session_id=self.parent.session_id,
                pending_blocked_printers=blocked, operations=self.choices(),
                resolved_challenge=self.resolved, updated_at=self.parent.wall()))
