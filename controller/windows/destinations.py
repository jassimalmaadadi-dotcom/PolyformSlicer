"""Address-only destinations owned by the current Windows gateway identity."""
import hashlib

from controller import further_printers

RECORD = "further-printer-routes"


class FurtherPrinterStore:
    def __init__(self, vault, gateway_secret, lock, *, active):
        self.vault = vault
        self.scope = hashlib.sha256(gateway_secret.encode("ascii")).hexdigest()
        self.lock = lock
        self.active = active

    def read(self):
        with self.lock:
            if not self.active():
                return []
            record = self.vault.read(RECORD)
            if record is None:
                return []
            if type(record) is not dict or set(record) != {"scope", "schema_version", "hosts"}:
                raise ValueError("invalid_printer_list")
            if record["scope"] != self.scope:
                return []
            return further_printers.parse({"schema_version": record["schema_version"], "hosts": record["hosts"]})

    def write(self, values):
        document = further_printers.document(values)
        with self.lock:
            if not self.active():
                raise OSError("printer_list_scope_changed")
            self.vault.write(RECORD, {**document, "scope": self.scope})
        return document["hosts"]

    def targets(self):
        try:
            return further_printers.targets(self.read())
        except (OSError, TypeError, ValueError):
            # A damaged list never expands the original main-printer routes.
            return frozenset()
