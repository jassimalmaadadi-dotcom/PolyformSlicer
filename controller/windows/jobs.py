"""Windows binding for the controller's durable LAN job and storage ledgers.

The caller owns qualification and lifecycle of the printer transport and
artifact store. A report-only host has neither and must leave these routes
disabled. No credentials are read here.
"""

from contextlib import ExitStack, contextmanager
import hashlib
import os
from pathlib import Path
import sqlite3
import stat

from controller.server.lan_print import LanPrintError, LanPrintJobs
from controller.server.printer_storage import PrinterStorageError, PrinterStorageOperations, require
from controller.server.service import ControllerError

from .artifacts import open_private_file
from .pairing import valid_printer
from .sender import WindowsPrinterTransport as WindowsPrinterTransport
from .vault import file_info, secure_directory


def open_private_ledger(path):
    """Use the same operator-only permissions as the Windows host database."""
    path = Path(path)
    secure_directory(path.parent, protected=True)
    try:
        with path.open("xb"):
            pass
    except FileExistsError:
        pass

    def validate_files():
        file_info(path)
        for suffix in ("-shm", "-wal", "-journal"):
            sibling = path.with_name(path.name + suffix)
            if os.path.lexists(sibling):
                file_info(sibling)

    validate_files()
    database = sqlite3.connect(str(path), check_same_thread=False, isolation_level=None)
    try:
        database.row_factory = sqlite3.Row
        if database.execute("PRAGMA journal_mode=WAL").fetchone()[0].lower() != "wal":
            raise LanPrintError("private_database_required", 500)
        database.execute("PRAGMA synchronous=FULL")
        validate_files()
        return database
    except BaseException:
        database.close()
        raise


class WindowsLanPrintJobs(LanPrintJobs):
    _open_database = staticmethod(open_private_ledger)


class WindowsPrinterStorage(PrinterStorageOperations):
    _open_database = staticmethod(open_private_ledger)

    @staticmethod
    def _cached_file_info(path):
        try:
            return file_info(path)
        except OSError:
            raise PrinterStorageError("storage_download_cache_invalid", 409) from None

    @staticmethod
    def _open_download_file(path, *, mode):
        descriptor = open_private_file(path, attributes=mode == 0o600)
        try:
            info = os.fstat(descriptor)
            require(bool(info.st_mode & stat.S_IWRITE) == (mode == 0o600),
                    "storage_download_changed", 409)
            return os.fdopen(descriptor, "rb")
        except BaseException:
            os.close(descriptor)
            raise

    @staticmethod
    def _seal_download(file):
        os.chmod(file.fileno(), stat.S_IREAD)


@contextmanager
def attach(service, selected, *, transport, ledgers=None):
    """Attach qualified transport before the controller starts serving HTTPS.

    `transport` implements the existing PrinterLink command/event interface,
    including generation checks and a shutdown that drains callbacks. The
    host must stop its HTTP listener before leaving this context.
    """
    if (transport is None or service.storage is None or service.lan_print is not None
            or service.printer_storage is not None or not valid_printer(selected)):
        raise ControllerError("windows_job_routes_unavailable", 501)

    classes = ledgers or (WindowsLanPrintJobs, WindowsPrinterStorage)
    print_ledger, storage_ledger = classes
    serial_sha256 = hashlib.sha256(selected["serial"].encode()).hexdigest()
    version_print = isinstance(transport, WindowsPrinterTransport)

    def model_fence():
        return service.model_write_block(serial_sha256)

    def print_fence():
        return project_model_fence() or service.lan_print_fence(serial_sha256)

    def project_model_fence():
        return service.model_write_block(serial_sha256, a1_project=True) if version_print else model_fence()

    def version_printer_type():
        return service.lan_a1_version_printer_type(serial_sha256)

    identity = dict(controller_id=service.controller_id, session_id=service.session_id,
                    printer_serial_sha256=serial_sha256)
    with ExitStack() as lifetime:
        jobs = print_ledger(service.root / "lan-prints.sqlite3", transport, enabled=True,
                            artifact_lookup=service.lan_print_artifact, fence=print_fence,
                            mutation_fence=project_model_fence, wall=service.wall, clock=service.clock,
                            feed_identity=lambda: service.lan_feed_identity(serial_sha256),
                            a1_version_printer_type=version_printer_type if version_print else None,
                            rack_printer_model=lambda: service.lan_rack_printer_model(serial_sha256),
                            rack_fence=lambda: service.lan_print_fence(serial_sha256), **identity)
        lifetime.callback(jobs.close)
        storage = storage_ledger(service.root / "printer-storage.sqlite3", transport, enabled=True,
                                 artifact_lookup=service.lan_print_artifact, artifacts_root=service.artifacts,
                                 storage_budget=service.storage, mutation_fence=model_fence, wall=service.wall,
                                 fence=lambda: service.lan_print_fence(serial_sha256) or jobs.fence_code(), **identity)
        lifetime.callback(storage.close)
        transport.listener = jobs
        transport.storage_listener = storage
        lifetime.callback(setattr, transport, "listener", None)
        lifetime.callback(setattr, transport, "storage_listener", None)
        lifetime.callback(transport.shutdown)
        transport.start()
        service.lan_print, service.printer_storage = jobs, storage
        try:
            yield
        finally:
            service.lan_print, service.printer_storage = None, None
