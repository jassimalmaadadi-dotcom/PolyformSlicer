"""Supervision of the Mac printer-link helper (StudioPrinterLink.app).

The helper is the only process that holds or uses the printer's access code
(it reads its own Keychain item). It uploads a package over FTPS and publishes
Bambu's project_file once, only with a one-time go token from the LAN print
ledger (lan_print.LanPrintJobs). This module, modeled on bambu_bridge.py:
* checks the pinned SHA-256 of the executable before every launch;
* passes a closed, secret-free JSON config through --config-fd (never argv or
  env): {printer_host (private IPv4 only), serial, keychain_service,
  artifacts_root};
* speaks NDJSON over stdin/stdout, dropping lines over MAX_LINE, and never
  reads or logs the helper's stderr;
* restarts the helper with capped backoff, and tells the ledger whenever a
  helper process ends so nothing of it can be sent again.

Commands in (phase 1): start, send, nozzle_mapping, shutdown. The phase 2
control commands ("control", "send_control") are reserved and refused here.
Events out: started, upload_progress, ready, not_sent, result, watch, the
read-only nozzle_mapping reply, and error (only one naming a request_id, the
failure of that hotend query, is passed to the ledger).
"""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import select
import subprocess
import threading
import time

BACKOFF_SECONDS = (1, 3, 10, 30)
MAX_LINE = 256 * 1024
WRITE_TIMEOUT_SECONDS = 2
KEYCHAIN_SERVICE = "org.polyform.Studio.controller-print"
CONFIG_KEYS = frozenset({"enabled", "executable", "executable_sha256", "root"})
LAUNCH_KEYS = ("printer_host", "serial", "keychain_service", "artifacts_root")
COMMANDS = frozenset({"start", "send", "nozzle_mapping", "storage"})
RESERVED_COMMANDS = frozenset({"control", "send_control"})   # phase 2 hook; refused in phase 1
LEDGER_EVENTS = frozenset({"upload_progress", "ready", "not_sent", "result", "watch", "nozzle_mapping"})
PRIVATE_IPV4 = tuple(ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
VERSION = re.compile(r"[A-Za-z0-9._+-]{1,64}")


class PrinterLinkConfigError(ValueError):
    pass


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _absolute(value):
    return (type(value) is str and value and "\x00" not in value and os.path.isabs(value) and
            os.path.normpath(value) == value)


def parse_config(value):
    """Validate the optional worker-config "lan_print" section (exact keys)."""
    if type(value) is not dict or set(value) != CONFIG_KEYS or type(value["enabled"]) is not bool:
        raise PrinterLinkConfigError("invalid_lan_print_configuration")
    if not _absolute(value["executable"]) or not _absolute(value["root"]):
        raise PrinterLinkConfigError("invalid_lan_print_configuration")
    if type(value["executable_sha256"]) is not str or re.fullmatch(r"[0-9a-f]{64}", value["executable_sha256"]) is None:
        raise PrinterLinkConfigError("invalid_lan_print_configuration")
    executable, root = Path(value["executable"]), Path(value["root"])
    if executable == root or not executable.is_relative_to(root):
        raise PrinterLinkConfigError("invalid_lan_print_configuration")
    return dict(value)


def private_ipv4(host):
    """True only for an RFC 1918 IPv4 address literal."""
    try:
        address = ipaddress.ip_address(host) if type(host) is str else None
    except ValueError:
        return False
    return (address is not None and address.version == 4 and str(address) == host and
            any(address in network for network in PRIVATE_IPV4))


def launch_config(printer_host, serial, artifacts_root, keychain_service=KEYCHAIN_SERVICE):
    """The closed, secret-free config the helper reads from --config-fd."""
    if not private_ipv4(printer_host):
        raise PrinterLinkConfigError("invalid_lan_print_printer")
    if type(serial) is not str or re.fullmatch(r"[A-Z0-9]{10,32}", serial) is None:
        raise PrinterLinkConfigError("invalid_lan_print_printer")
    if keychain_service != KEYCHAIN_SERVICE:
        raise PrinterLinkConfigError("invalid_lan_print_configuration")
    if not _absolute(str(artifacts_root)):
        raise PrinterLinkConfigError("invalid_lan_print_configuration")
    return {"printer_host": printer_host, "serial": serial, "keychain_service": keychain_service,
            "artifacts_root": str(artifacts_root)}


def helper_environment(parent=None):
    """Keep the helper environment small without inventing an empty home.

    The sealed guardian may omit HOME. macOS then uses the user's account
    home for Keychain; HOME="" instead makes the same credential unavailable.
    """
    parent = os.environ if parent is None else parent
    environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"}
    owner_home = parent.get("HOME")
    if owner_home:
        environment["HOME"] = owner_home
    return environment


class PrinterLink:
    def __init__(self, config, *, printer_host, serial, artifacts_root, clock=time.monotonic,
                 popen=subprocess.Popen, verify=_sha256):
        self.config = parse_config(config)
        if self.config["enabled"] is not True:
            raise PrinterLinkConfigError("lan_print_disabled")
        self.launch = launch_config(printer_host, serial, artifacts_root)
        self.clock, self.popen, self.verify = clock, popen, verify
        self.lock = threading.Lock()
        self.write_lock = threading.Lock()
        self.stop_event = threading.Event()
        self.process = None
        self.thread = None
        self.generation = 0
        self.state = {"running": False, "started": False, "credential": None, "version": None,
                      "last_error": None, "restarts": 0}
        self.listener = None   # lan_print.LanPrintJobs, set by the trusted launcher
        self.storage_listener = None  # independent durable file-operation ledger

    def argv(self, config_fd):
        return [self.config["executable"], "--config-fd", str(config_fd)]

    def _verified(self):
        try:
            return self.verify(self.config["executable"]) == self.config["executable_sha256"]
        except OSError:
            return False

    # ----- state -----------------------------------------------------------------------
    def helper_state(self):
        with self.lock:
            if not self.state["running"]:
                return "unavailable"
            if not self.state["started"]:
                return "starting"
            return "ready" if self.state["credential"] == "ok" else "credential_unavailable"

    def ready_generation(self):
        """The current helper process's generation when it is ready, else None."""
        with self.lock:
            if (self.process is not None and self.state["running"] and self.state["started"] and
                    self.state["credential"] == "ok"):
                return self.generation
            return None

    def snapshot(self):
        with self.lock:
            return {"running": self.state["running"], "version": self.state["version"],
                    "last_error": self.state["last_error"], "restarts": self.state["restarts"]}

    # ----- lines from the helper -------------------------------------------------------------
    def handle_line(self, line, generation=None):
        """Apply one helper output line. Unknown or malformed lines are ignored:
        nothing one line holds (bad JSON, deep nesting, an "event" that is not
        a string) may raise out of here, because that would end the helper
        session and settle every job in flight."""
        try:
            if len(line) > MAX_LINE:
                return
            event = json.loads(line)
        except (ValueError, UnicodeError, RecursionError, TypeError, MemoryError):
            return
        if type(event) is not dict:
            return
        kind = event.get("event")
        if type(kind) is not str:
            return
        if kind == "started":
            credential = event.get("credential")
            version = event.get("version")
            with self.lock:
                if generation is not None and generation != self.generation:
                    return
                self.state["started"] = True
                self.state["credential"] = credential if credential in ("ok", "unavailable") else "unavailable"
                self.state["version"] = version if type(version) is str and VERSION.fullmatch(version) else None
            return
        if kind == "storage_result":
            listener = self.storage_listener
            if listener is not None:
                try: listener.handle_event(event, generation)
                except Exception: pass
            return
        listener = self.listener
        # A helper "error" reaches the ledger only when it answers a hotend
        # query (it names its request_id); a bare error never touches a job.
        if listener is not None and (kind in LEDGER_EVENTS or
                                     (kind == "error" and type(event.get("request_id")) is str)):
            try:
                listener.handle_event(event, generation)
            except Exception:
                pass

    def _read(self, stream, generation):
        discarding = False
        while not self.stop_event.is_set():
            line = stream.readline(MAX_LINE + 1)
            if not line:
                return
            complete = line.endswith(b"\n")
            if discarding:
                discarding = not complete
                continue
            if len(line) > MAX_LINE:
                discarding = not complete   # overlong: drop it, through its newline
                continue
            self.handle_line(line, generation)

    # ----- process ---------------------------------------------------------------------------
    def _run_once(self):
        if not self._verified():
            with self.lock:
                self.state["last_error"] = "helper_files_changed"
            return
        read_fd, write_fd = os.pipe()
        try:
            try:
                os.write(write_fd, json.dumps(self.launch, separators=(",", ":")).encode())
            finally:
                os.close(write_fd)
            env = helper_environment()
            process = self.popen(self.argv(read_fd), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, env=env, cwd=self.config["root"], pass_fds=(read_fd,),
                                 close_fds=True)
        finally:
            os.close(read_fd)
        try:
            os.set_blocking(process.stdin.fileno(), False)
        except (OSError, ValueError, AttributeError):
            pass
        with self.lock:
            self.generation += 1
            generation = self.generation
            self.process = process
            self.state.update(running=True, started=False, credential=None, version=None, last_error=None)
        try:
            self._read(process.stdout, generation)
        finally:
            with self.lock:
                self.state.update(running=False, started=False, credential=None)
                self.process = None
            if self.listener is not None:
                try:
                    self.listener.helper_stopped(generation)
                except Exception:
                    pass
            if process.poll() is None:
                self._write(process, b'{"cmd":"shutdown"}\n')
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
            # Closed under the write lock, so a late write can never reach a
            # reused descriptor.
            with self.write_lock:
                for stream in (process.stdin, process.stdout):
                    try:
                        stream.close()
                    except (OSError, ValueError, AttributeError):
                        pass

            # Resource reservations belong to the helper until it is confirmed
            # stopped, not merely until its stdout closes.
            if self.storage_listener is not None and process.poll() is not None:
                try: self.storage_listener.helper_stopped(generation)
                except Exception: pass

    def _loop(self):
        attempt = 0
        while not self.stop_event.is_set():
            started = self.clock()
            try:
                self._run_once()
            except Exception:   # fixed category only; never the exception text
                with self.lock:
                    self.state["last_error"] = "helper_launch_failed"
            if self.stop_event.is_set():
                break
            attempt = 0 if self.clock() - started > 120 else attempt + 1
            with self.lock:
                self.state["restarts"] += 1
            self.stop_event.wait(BACKOFF_SECONDS[min(attempt, len(BACKOFF_SECONDS) - 1)])

    def start(self):
        self.thread = threading.Thread(target=self._loop, name="studio-printer-link", daemon=True)
        self.thread.start()

    def _write(self, process, data, timeout=WRITE_TIMEOUT_SECONDS):
        """Bounded write of whole lines; False when the helper does not take them."""
        deadline = self.clock() + timeout
        view = memoryview(data)
        with self.write_lock:
            try:
                if process.stdin.closed:
                    return False
                fd = process.stdin.fileno()
            except (OSError, ValueError, AttributeError):
                return False
            poller = select.poll()
            poller.register(fd, select.POLLOUT)
            while view:
                remaining = deadline - self.clock()
                if remaining <= 0:
                    return False
                try:
                    ready = poller.poll(max(1, int(remaining * 1000)))
                    if not ready or ready[0][1] & (select.POLLERR | select.POLLHUP | select.POLLNVAL):
                        return False
                    view = view[os.write(fd, view):]
                except BlockingIOError:
                    continue
                except (OSError, ValueError):
                    return False
        return True

    def send(self, command, *, generation=None):
        """Ledger commands only. With a generation, only that helper process gets it."""
        if type(command) is not dict or command.get("cmd") not in COMMANDS:
            raise ValueError("unsupported_printer_link_command")
        with self.lock:
            process = self.process
            current = self.generation
        if process is None or (generation is not None and generation != current):
            return False
        data = (json.dumps(command, separators=(",", ":"), allow_nan=False) + "\n").encode()
        return self._write(process, data)

    def shutdown(self, timeout=8):
        self.stop_event.set()
        with self.lock:
            process = self.process
        if process is not None:
            self._write(process, b'{"cmd":"shutdown"}\n')
        if self.thread is not None:
            self.thread.join(timeout=timeout / 2)
            if self.thread.is_alive() and process is not None and process.poll() is None:
                process.kill()   # its jobs are mapped by helper_stopped, never resent
            self.thread.join(timeout=timeout / 2)
        return self.thread is None or not self.thread.is_alive()
