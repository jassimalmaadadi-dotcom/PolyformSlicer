"""Read cached reports and durable jobs only. Never query or control a printer."""
from contextlib import closing
import os
import re
import sqlite3
import threading
import time

from controller.server.artifact_transfers import IDLE_SECONDS
from controller.server.printer_recovery import promotion_blocked
from .vault import file_info

TERMINAL = ("idle", "finished", "failed")


class ActivityGate:
    """Admit a complete HTTP request or relay stream, or fence it before work begins."""
    def __init__(self):
        self.lock = threading.Lock()
        self.active = 0
        self.fenced = False

    def enter(self):
        with self.lock:
            if self.fenced:
                return False
            self.active += 1
            return True

    def leave(self):
        with self.lock:
            self.active -= 1

    def freeze(self):
        with self.lock:
            if self.fenced or self.active:
                return False
            self.fenced = True
            return True

    def thaw(self):
        with self.lock:
            self.fenced = False


def _read_ledger(path):
    if os.name == "nt":
        for suffix in ("", "-wal", "-shm", "-journal"):
            item = path.with_name(path.name + suffix)
            if os.path.lexists(item):
                file_info(item)
    if path.resolve(strict=True) != path:
        raise ValueError("unsafe activity ledger")
    database = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0)
    database.execute("PRAGMA trusted_schema=OFF")
    return closing(database)


def ledgers_idle(root, *, last_terminal=None):
    """Check after blocking new work, including dormant secondary and chunk ledgers."""
    with _read_ledger(root / "jobs.sqlite3") as db:
        if db.execute("SELECT 1 FROM jobs WHERE state IN ('accepted','awaiting_execution','running') LIMIT 1").fetchone():
            return False
        tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        resolution = (" AND NOT (kind='print' AND EXISTS (SELECT 1 FROM print_resolutions WHERE job=jobs.id))"
                      if "print_resolutions" in tables else "")
        if db.execute("SELECT 1 FROM jobs WHERE state='uncertain'" + resolution + " LIMIT 1").fetchone():
            return False
        if "task_control_requests" in tables and db.execute(
                "SELECT 1 FROM task_control_requests WHERE state IN ('accepted','running','uncertain') LIMIT 1").fetchone():
            return False
    with _read_ledger(root / "lan-prints.sqlite3") as db:
        if db.execute("""SELECT 1 FROM lan_print_jobs WHERE state IN ('uploading','sending','sent')
                OR (state IN ('uncertain','attention','unconfirmed') AND acknowledged=0)
                OR (state='printing' AND (typeof(updated_at) NOT IN ('real','integer') OR updated_at<=0
                     OR updated_at>=?)) LIMIT 1""", (last_terminal or 0,)).fetchone():
            return False
    with _read_ledger(root / "printer-storage.sqlite3") as db:
        if db.execute("""SELECT 1 FROM printer_storage_operations WHERE state='running'
                OR (state='uncertain' AND acknowledged=0) LIMIT 1""").fetchone():
            return False
    children = [p for p in root.iterdir() if re.fullmatch(r"printer-[0-9a-f]{64}", p.name)]
    if any(promotion_blocked(root, child.name[8:]) for child in children):
        return False
    # A cancelled client can leave a resumable chunk between requests, including
    # after a host restart. Use the protocol's own expiration without modifying it.
    for directory in [root, *children]:
        transfers = directory / "artifact-transfers.sqlite3"
        if os.path.lexists(transfers):
            with _read_ledger(transfers) as db:
                if db.execute("""SELECT 1 FROM artifact_transfers WHERE state IN ('creating','uploading')
                    AND (typeof(touched) NOT IN ('integer','real') OR touched>?) LIMIT 1""",
                              (time.time() - IDLE_SECONDS,)).fetchone():
                    return False
        artifacts = directory / "artifacts"
        if (artifacts.resolve(strict=True) != artifacts or
                any(p.name.startswith(".incoming-") for p in artifacts.iterdir())):
            return False
    return True


def service_idle(service):
    fleet = service.fleet_snapshot()
    if not fleet or not fleet.get("printers"):
        return False
    if any(p.get(field) in ("preparing", "printing", "paused")
           for p in fleet["printers"] for field in ("state", "print_files_state")):
        return False
    contexts = service.printer_contexts
    with contexts.lock:
        if contexts.closed:
            return False
        for key, child in [(service.printer_fleet.primary["id"], service), *contexts.children.items()]:
            if (getattr(child, "requests", 0) or child.upload_lock.locked() or child.storage.held
                    or child.lan_print.link.ready_generation() is None or child.lan_print.fence_code()
                    or child.printer_storage.fence_code() or child.current_printer_state(key) not in TERMINAL):
                return False
        with service.lock:
            receipt = service._native_model_sink.terminal_receipt
            if receipt is None:
                return False
        return (ledgers_idle(service.root, last_terminal=receipt.received_at)
                and service.current_printer_state(service.printer_fleet.primary["id"]) in TERMINAL)


def reserve_restart(host, *, paused):
    """Called on the UI thread when no setup action or other modal can begin."""
    if not host.lock.acquire(blocking=False):
        return False
    try:
        if not host.activity.freeze():
            return False
        admitted = False
        try:
            if host.vault.read("pending") is not None:
                return False
            configured = bool(host.identity and host.identity.get("printer"))
            if not configured or paused:
                if host.thread and host.thread.is_alive():
                    return False
                root = host.vault.root / "controller"
                admitted = ledgers_idle(root) if os.path.lexists(root) else not configured
            elif (host.identity.get("activation") and host.ready.is_set() and not host.cancel.is_set()
                  and host.thread and host.thread.is_alive() and host.service is not None):
                admitted = service_idle(host.service) and not host.cancel.is_set()
            return admitted
        except Exception:
            return False  # A missing report, busy database or unsafe path always defers.
        finally:
            if not admitted:
                host.activity.thaw()
    finally:
        host.lock.release()
