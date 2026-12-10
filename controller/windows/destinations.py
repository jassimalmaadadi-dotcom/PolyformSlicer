"""Address-only destinations owned by the current Windows gateway identity."""
import hashlib

from controller import further_printers

RECORD = "further-printer-routes"


class FurtherPrinterStore:
    def __init__(self, vault, gateway_secret, lock, *, active, history_complete=lambda paired: False):
        self.vault = vault
        self.scope = hashlib.sha256(gateway_secret.encode("ascii")).hexdigest()
        self.lock = lock
        self.active = active
        self.history_complete = history_complete

    def pairing_history_complete(self, paired):
        with self.lock:
            return self.active() and self.history_complete(paired)

    def read_document(self):
        with self.lock:
            if not self.active():
                raise OSError("printer_list_scope_changed")
            record = self.vault.read(RECORD)
            if record is None:
                return further_printers.document([])
            if type(record) is not dict or "scope" not in record:
                raise ValueError("invalid_printer_list")
            if record["scope"] != self.scope:
                return further_printers.document([])
            return further_printers.validate_document({k: v for k, v in record.items() if k != "scope"})

    def write_document(self, document):
        further_printers.validate_document(document)
        with self.lock:
            if not self.active():
                raise OSError("printer_list_scope_changed")
            self.vault.write(RECORD, {**document, "scope": self.scope})
        return document

    def read(self):
        return further_printers.route_hosts(self.read_document())

    def write(self, values):
        return self.write_document(further_printers.document(values))["hosts"]

    def targets(self):
        try:
            return further_printers.targets(self.read())
        except (OSError, TypeError, ValueError):
            # A damaged list never expands the original main-printer routes.
            return frozenset()
