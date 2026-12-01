"""Explicit trusted startup for read-only print alerts. Never activated on import."""
import hashlib
import json
import os
from pathlib import Path
import stat
import threading

from .print_notifications import APNsProvider, APNsTokenAuthorization, NotificationError, NotificationReportSink, PrintNotifications, http2_request
from .report_stream import MacReportSubscriber

NATIVE_CONFIG = "print-notifications.json"
NATIVE_KEY = "print-notifications.p8"
STUDIO_TOPIC = "org.polyform.Studio"


class NotificationRuntime:
    def __init__(self, outbox, subscriber=None):
        if subscriber is not None and outbox.printer_key != subscriber.serial_hash:
            raise NotificationError("notification_printer_changed")
        self.outbox, self.subscriber, self.provider = outbox, subscriber, outbox.provider
        self.cancel = threading.Event()
        self.threads = []
        self.source_state = "not_started"
        self._closed = False
        self._shared_sink = None

    def start(self):
        if self.threads or self._closed:
            raise NotificationError("notification_runtime_already_started")
        self.source_state = "waiting_for_report"
        delivery = threading.Thread(target=self._deliver, name="studio-notification-delivery", daemon=True)
        delivery.start()
        self.threads.append(delivery)
        if self.subscriber is not None:
            reports = threading.Thread(target=self._reports, name="studio-notification-status", daemon=True)
            reports.start()
            self.threads.append(reports)

    def _sink(self, session, serial):
        sink = NotificationReportSink(self.outbox, session_id=session, serial_sha256=serial)
        self.source_state = "subscribed"
        return sink

    def receive_shared_report(self, payload, receipt):
        """Called only by the native authenticated report consumer."""
        if self._closed:
            return
        try:
            if self._shared_sink is None:
                self._shared_sink = self._sink(receipt.session_id, receipt.serial_sha256)
            self._shared_sink.receive(payload, receipt)
            if self._shared_sink.closed:
                self.source_state = "unavailable"
        except Exception:
            # Optional outbox faults cannot take the native printer report down.
            if self._shared_sink is not None:
                self._shared_sink.disconnect()
            self.source_state = "observation_needs_attention"

    def disconnect_shared_report(self, session):
        if self._shared_sink is not None and self._shared_sink.session == session:
            self._shared_sink.disconnect()
            self._shared_sink = None
            self.source_state = "disconnected"

    def _reports(self):
        delay = 3
        while not self.cancel.is_set():
            try:
                self.subscriber.run_once(self._sink, cancel=self.cancel)
                self.source_state = "disconnected"
            except Exception:
                self.source_state = "unavailable" # never forward raw helper errors
            if self.cancel.wait(delay):
                break
            delay = min(60, delay * 2)

    def _deliver(self):
        while not self.cancel.wait(1):
            try:
                self.outbox.deliver_pending()
            except Exception:
                # An outbox fault is visible through status; it never restarts
                # printer tasks or changes uncertain delivery records.
                self.source_state = "delivery_needs_attention"

    def status(self):
        return {**self.outbox.status(), "source_state": self.source_state}

    def register(self, *args):
        return self.outbox.register(*args)

    def unregister(self, *args):
        return self.outbox.unregister(*args)

    def close(self):
        if self._closed:
            return
        self._closed = True
        self.cancel.set()
        for thread in self.threads:
            thread.join(timeout=15)
        # Never close SQLite under a still-running callback. A misbehaving
        # injected provider can delay cleanup, but cannot cause replay.
        if not any(thread.is_alive() for thread in self.threads):
            self.outbox.close()


def prepare_notification_runtime(service, config_path, *, expected_serial=None):
    """Read only an explicitly supplied owner-private config; do not start.

    No key lookup/discovery. APNs key is an explicit private path; printer
    authentication uses this app's existing enrolled Keychain credential.
    """
    fd = os.open(config_path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600 or not 0 < info.st_size <= 16384:
            raise NotificationError("private_notification_config_required")
        raw = os.read(fd, 16385)
    finally:
        os.close(fd)
    config = _parse_config(raw)
    if (type(config) is not dict or set(config) != {"schema_version", "enabled", "subscriber", "apns"}
            or type(config["schema_version"]) is not int or config["schema_version"] != 1 or config["enabled"] is not True):
        raise NotificationError("invalid_notification_configuration")
    source, apns = config["subscriber"], config["apns"]
    if (type(source) is not dict or set(source) != {"executable", "executable_sha256", "host", "serial"}
            or type(apns) is not dict or set(apns) != {"topic", "environment", "key_id", "team_id", "key_path"}
            or (expected_serial is not None and source["serial"] != expected_serial)):
        raise NotificationError("invalid_notification_configuration")
    subscriber = MacReportSubscriber(**source, enabled=True, request_initial_status=True, status_refresh_seconds=30)
    subscriber._verify() # local hash/ownership check only; no launch or network
    key_path = Path(apns["key_path"])
    if not key_path.is_absolute():
        raise NotificationError("private_apns_key_required")
    provider = _prepare_provider(apns, key_path)
    outbox = PrintNotifications(service.root / "print-notifications.sqlite3", printer_key=subscriber.serial_hash, provider=provider)
    return NotificationRuntime(outbox, subscriber)


def prepare_native_notification_runtime(service, private, expected_serial):
    """Read opt-in only from the admitted installation's owner-private directory."""
    from controller.fresh_install import read_private
    private = Path(private)
    path = private / NATIVE_CONFIG
    try:
        raw = read_private(path, 16384)
    except FileNotFoundError:
        if path.is_symlink():
            raise NotificationError("private_notification_config_required") from None
        return None
    config = _parse_config(raw)
    if type(config) is not dict or type(config.get("schema_version")) is not int or config["schema_version"] != 1:
        raise NotificationError("invalid_notification_configuration")
    if set(config) == {"schema_version", "enabled"} and config["enabled"] is False:
        return None
    printer_key = hashlib.sha256(expected_serial.encode()).hexdigest()
    if (set(config) != {"schema_version", "enabled", "printer_serial_sha256", "apns"}
            or config["enabled"] is not True or config["printer_serial_sha256"] != printer_key):
        raise NotificationError("invalid_notification_configuration")
    apns = config["apns"]
    if (type(apns) is not dict or set(apns) != {"topic", "environment", "key_id", "team_id"}
            or apns["topic"] != STUDIO_TOPIC or apns["environment"] not in ("development", "production")):
        raise NotificationError("invalid_notification_configuration")
    provider = _prepare_provider(apns, private / NATIVE_KEY)
    database = service.root / ("print-notifications-" + apns["environment"] + "-" + printer_key + ".sqlite3")
    return NotificationRuntime(PrintNotifications(database, printer_key=printer_key, provider=provider))


def _parse_config(raw):
    from .task_observation import _unique_object, _reject_constant
    return json.loads(raw, object_pairs_hook=_unique_object, parse_constant=_reject_constant)


def _prepare_provider(apns, key_path):
    try:
        from importlib import import_module
        for package in ("httpx", "h2", "cryptography"):
            import_module(package)
    except ImportError:
        raise NotificationError("notification_dependencies_missing") from None
    auth = APNsTokenAuthorization.from_private_key(key_path, key_id=apns["key_id"], team_id=apns["team_id"])
    return APNsProvider(topic=apns["topic"], environment=apns["environment"], authorization=auth, request=http2_request)
