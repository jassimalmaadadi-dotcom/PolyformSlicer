"""Desktop-enrolled secondary print and storage authorities. No gateway or pairing changes."""
from contextlib import ExitStack, contextmanager
import hashlib
import re
import sqlite3
import threading

from controller import further_printers as fleet
from .service import ControllerError
from .lan_print import LanPrintError
from .printer_storage import PrinterStorageError
from .printer_recovery import DesktopRecovery, PromotedHistory, history_directory, promotion_blocked

RECORD = "print-printers"


def enrolled(document, scope, primary, *, validate_windows=None):
    """Only an operator record for this pairing scope can grant print/file access."""
    if document is None:
        return {}
    if (type(document) is not dict or set(document) != {"schema_version", "scope", "printers"}
            or type(document["schema_version"]) is not int or document["schema_version"] != 1
            or not scope or document["scope"] != scope or type(document["printers"]) is not list
            or len(document["printers"]) > fleet.MAX_PRINTERS):
        raise ValueError("invalid_print_printers")
    result, hosts = {}, {primary["host"]}
    for printer in document["printers"]:
        if type(printer) is not dict:
            raise ValueError("invalid_print_printer")
        selected = dict(printer)
        if "credential_revision" in selected:
            fleet._uuid(selected.pop("credential_revision"))
        if ((not validate_windows(selected) if validate_windows else set(selected) != {"name", "host", "serial"})
                or type(selected["serial"]) is not str or not re.fullmatch("[A-Z0-9]{10,32}", selected["serial"])):
            raise ValueError("invalid_print_printer")
        key = hashlib.sha256(printer["serial"].encode("ascii")).hexdigest()
        fleet.member(dict(id=key, host=printer["host"], name=printer["name"]))
        if key == primary["id"] or key in result or printer["host"] in hosts:
            raise ValueError("duplicate_print_printer")
        result[key] = dict(printer)
        hosts.add(printer["host"])
    return result


def mac_reader(private, store, primary):
    def read():
        document = fleet._read_private_json(private / (RECORD + ".json"))
        return enrolled(None if document is fleet._MISSING else document, store.scope, primary)
    return read


def request_owner(headers):
    devices = headers.get_all("X-Polyform-Device-Class", [])
    installations = headers.get_all("X-Polyform-Installation-ID", [])
    sessions = headers.get_all("X-Polyform-Mobile-Session", [])
    try:
        if len(devices) == len(installations) == len(sessions) == 1 and devices[0] in fleet.DEVICE_CLASSES:
            installation = fleet._uuid(installations[0])
            owner = hashlib.sha256(f"{devices[0]}/{installation}".encode("ascii")).hexdigest()
            return owner, fleet._uuid(sessions[0])
    except ValueError:
        pass
    raise ControllerError("not_found", 404)


class Grant:
    """A live request belongs to one installation and one mobile session.
    Durable recovery belongs to that same installation across reconnects.
    """
    def __init__(self, registry, key, caller, selected):
        self.registry, self.key, self.caller, self.selected = registry, key, caller, selected
        self.owner = caller[0]

    def __call__(self):
        return not self.registry.closed and self.registry.available(self.caller).get(self.key) == self.selected

    def owns(self, kind, identifier):
        parent = self.registry.parent
        with parent.lock:
            row = parent.db.execute("SELECT printer, ledger, owner FROM printer_operation_owners "
                                    "WHERE kind=? AND id=?", (kind, identifier)).fetchone()
            return None if row is None else tuple(row) == (self.key, "secondary", self.owner)

    def require(self, kind, identifier, *, creating=False):
        if not self() or self.owns(kind, identifier) is False:
            raise ControllerError("printer_operation_conflict" if creating else "not_found", 409 if creating else 404)

    def status(self, child):
        result = child.status()
        for section, kind, key in (("lan_print", "print", "job_id"), ("printer_storage", "storage", "operation_id")):
            lane = result.get(section)
            if not lane:
                continue
            if lane["active"] and not self.owns(kind, lane["active"][key]):
                lane["active"] = None
            blocking = "blocking_" + key
            if lane[blocking] and not self.owns(kind, lane[blocking]):
                lane[blocking] = None
                if kind == "print":
                    lane["blocking_state"] = None
                    lane["admission_blocker"] = {"code": "print_job_in_progress"}
        if not self():
            raise ControllerError("not_found", 404)
        return result


class PrinterContexts:
    """One helper, monitor, subscription and durable ledger pair per enrolled serial.

    A request leases its context to the end of the response. Membership is also
    checked before handing off a mutation and before issuing the single print go.
    """
    def __init__(self, parent, read, attach):
        self.parent, self.read, self.attach = parent, read, attach
        self.lock = threading.RLock()
        self.children = {}
        self.closed = False
        with parent.lock:
            parent.db.execute("CREATE TABLE IF NOT EXISTS printer_operation_owners "
                              "(kind TEXT, id TEXT, printer TEXT NOT NULL, ledger TEXT NOT NULL, "
                              "owner TEXT NOT NULL, PRIMARY KEY(kind,id))")
            parent.db.execute("CREATE TABLE IF NOT EXISTS revoked_printer_grants "
                              "(scope TEXT, printer TEXT, owner TEXT, revision TEXT, PRIMARY KEY(scope,printer,owner))")
        self.scope = parent.printer_fleet.store.scope
        parent.printer_fleet.before_removal = self.revoke
        key = parent.printer_fleet.primary["id"]
        self.promoted = None
        self.recovery = DesktopRecovery(self)
        try:
            folder = history_directory(parent.root, key)
            if folder is not None:
                self.promoted = PromotedHistory(parent, folder, key)
                parent.printer_authorized = lambda: not self.closed and not self.promoted.blocked()
        except (ValueError, OSError, sqlite3.Error):
            parent.printer_authorized = lambda: False
        self._bind(parent, key)
        parent.printer_contexts = self
        self._restore_pending()

    def _restore_pending(self):
        # After a restart the owner may have lost the only mobile installation.
        # Reopen only a verified enrollment with a real outstanding hold. No
        # mobile lease, permission or print command is synthesized here.
        for key, selected in self.available().items():
            try:
                fleet._uuid(selected.get("credential_revision"))
                if not promotion_blocked(self.parent.root, key):
                    continue
                folder = history_directory(self.parent.root, key)
                if folder is None:
                    continue
                # Unsent uploads and interrupted reads settle locally. Only
                # ambiguous outcomes and pending terminal reports need a monitor.
                history = PromotedHistory(self.parent, folder, key)
                with history.lifetime:
                    pending = history.blocked()
                if pending and self.available().get(key) == selected:
                    self._open(key, selected)
            except (OSError, ValueError, TypeError, sqlite3.Error, ControllerError, LanPrintError, PrinterStorageError):
                # A corrupt or unavailable secondary must not impair the primary.
                continue

    def _bind(self, service, key):
        # Both helpers use the shared artifact directory and derive a download
        # path from the UUID. A UUID can therefore never belong to two printers.
        def claim(kind, identifier, grant):
            location = "primary" if service is self.parent else "secondary"
            if location == "secondary" and (grant is None or grant.key != key or not grant()):
                raise ControllerError("not_found", 404)
            owner = grant.owner if grant else ""
            if service is not self.parent:
                old = self.parent.lan_print if kind == "print" else self.parent.printer_storage
                with old.lock:
                    if old._row(identifier) is not None:  # Primary jobs from before migration.
                        raise ControllerError("printer_operation_conflict", 409)
            with self.parent.transaction():
                db = self.parent.db
                db.execute("INSERT OR IGNORE INTO printer_operation_owners VALUES(?,?,?,?,?)",
                           (kind, identifier, key, location, owner))
                row = db.execute("SELECT printer, ledger, owner FROM printer_operation_owners WHERE kind=? AND id=?",
                                 (kind, identifier)).fetchone()
                if not row or tuple(row) != (key, location, owner):
                    raise ControllerError("printer_operation_conflict", 409)
        if service is not self.parent:
            service.lan_print.enable_secondary_history()
        service.lan_print.claim_operation = claim
        service.printer_storage.claim_operation = claim

    def revoke(self, owner, removed, remaining):
        # Called while the fleet writer holds its lock, before a removal can
        # become visible. Re-publishing the old address cannot undo revocation.
        try:
            printers = self.read()
        except (OSError, ValueError, TypeError, KeyError):
            # A damaged secondary record cannot prevent a mobile removal.
            printers = {key: {} for key in removed}
        with self.parent.transaction():
            for key in removed & printers.keys():
                revision = printers[key].get("credential_revision", "")
                self.parent.db.execute("INSERT OR REPLACE INTO revoked_printer_grants VALUES(?,?,?,?)",
                                       (self.scope, key, owner if key in remaining else "*", revision))

    def available(self, caller=None):
        try:
            printers = self.read()
            owner, session = caller or (None, None)
            members = self.parent.printer_fleet.registered_hosts(owner, session)
            with self.parent.lock:
                revoked = {tuple(r) for r in self.parent.db.execute(
                    "SELECT printer, revision FROM revoked_printer_grants WHERE scope=? AND owner IN ('*',?)",
                    (self.scope, owner))}
            return {k: p for k, p in printers.items() if members.get(k) == p["host"]
                    and (k, p.get("credential_revision", "")) not in revoked}
        except (OSError, ValueError, TypeError, KeyError):
            return {}

    def activity(self):
        with self.lock:
            result = []
            for key, child in self.children.items():
                state = child.current_printer_state(key)
                if state in ("idle", "finished", "failed") and child.lan_print.awaiting_secondary_terminal():
                    state = "unknown"
                result.append(dict(printer_serial_sha256=key, state=state))
            return result

    def decorate(self, snapshot):
        allowed = self.available()
        try:
            enrolled_keys = self.read().keys()
        except (OSError, ValueError, TypeError, KeyError):
            enrolled_keys = ()
        current = {p["printer_serial_sha256"]: p["state"] for p in self.activity()}
        for member in snapshot["printers"]:
            if not member["primary"]:
                key = member["id"]
                member["print_files_enabled"] = key in allowed
                member["print_files_enrolled"] = key in enrolled_keys
                if key in current:
                    member["print_files_state"] = current[key]
        self._retire(allowed)
        return snapshot

    def _retire(self, allowed):
        with self.lock:
            for key, child in list(self.children.items()):
                if child.requests or child.selected == allowed.get(key):
                    continue
                if (child.current_printer_state(key) in ("printing", "preparing", "paused")
                        or child.lan_print.fence_code() == "print_job_in_progress"
                        or child.printer_storage.fence_code() is not None):
                    continue
                self.children.pop(key)
                child.lifetime.close()

    def _open(self, key, selected):
        with ExitStack() as stack:
            parent = self.parent
            child = type(parent)(parent.root / ("printer-" + key), parent.controller_id,
                                 clock=parent.clock, wall=parent.wall, printer_parent=parent)
            stack.callback(child.close)
            child.requests = 0
            child.selected = selected
            child.printer_authorized = lambda: not self.closed and self.available().get(key) == selected
            self.attach(stack, child, {k: v for k, v in selected.items() if k != "credential_revision"})
            self._bind(child, key)
            # A fast monitor can report before the ledgers have been bound.
            with child.lock:
                sink = getattr(child, "_native_model_sink", None)
                receipt = getattr(sink, "terminal_receipt", None)
                fresh_terminal = (receipt is not None and sink.expected_sha == key and not sink.closed
                                  and 0 <= child.clock() - receipt.received_uptime < 30)
            if fresh_terminal:
                child.lan_print.observe_secondary_terminal(receipt.received_at)
            child.lifetime = stack.pop_all()
            self.children[key] = child
            return child

    @contextmanager
    def acquire(self, key, owner):
        selected = self.available(owner).get(key)
        if selected is None:
            raise ControllerError("not_found", 404)
        authorized = Grant(self, key, owner, selected)
        with self.lock:
            if not authorized():
                raise ControllerError("not_found", 404)
            child = self.children.get(key)
            if child is not None and child.selected != selected:
                self._retire(self.available())
                child = self.children.get(key)
                if child is not None:
                    raise ControllerError("printer_context_busy", 409)
            if child is None:
                child = self._open(key, selected)
            child.requests += 1
        try:
            if not authorized():
                raise ControllerError("not_found", 404)
            yield child, authorized
        finally:
            with self.lock:
                child.requests -= 1
                if self.closed and not child.requests:
                    self.children.pop(key, None)
                    child.lifetime.close()

    def close(self):
        with self.lock:
            self.closed = True
            if self.promoted is not None:
                self.promoted.lifetime.close()
            for key, child in list(self.children.items()):
                if not child.requests:
                    self.children.pop(key)
                    child.lifetime.close()
