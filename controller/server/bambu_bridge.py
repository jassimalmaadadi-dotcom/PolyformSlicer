"""Supervision of the Studio Bambu bridge process.

The bridge (controller/bridge) loads Bambu's own networking library and emits
one JSON object per line. This module starts it with pinned executable and
library hashes, keeps the latest status, restarts it with capped backoff and
exposes a small, closed status shape.

Reads (get_status, refresh) can be written by anyone. The only other commands
are print-job commands (start_print, cancel_print and the read-only hotend
mapping query), and only bridge_print.BridgePrintJobs writes them, after it
has durably recorded the job. Print events are handed to that ledger.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import threading
import time

BACKOFF_SECONDS = (1, 3, 10, 30)
MAX_LINE = 256 * 1024
SUMMARY_KEYS = frozenset({
    "job_state", "progress_percent", "remaining_minutes", "layer", "total_layers", "job_name", "print_error",
    "home_flag", "bed_temp", "bed_target", "nozzle_temp", "nozzle_target", "chamber_temp", "hms_count",
    "lights", "ams_units", "external_spools", "extruders_raw"})
PRINT_COMMANDS = frozenset({"start_print", "cancel_print", "nozzle_mapping"})
PRINT_EVENTS = frozenset({"print_accepted", "print_progress", "print_wait", "print_result", "print_cancel_requested",
                          "nozzle_mapping", "nozzle_mapping_sent"})
CONFIG_KEYS = frozenset({"executable", "executable_sha256", "plugin", "plugin_sha256", "root", "cert_dir"})


class BambuBridgeConfigError(ValueError):
    pass


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def parse_config(value):
    """Validate the optional worker-config "bambu_bridge" section."""
    if type(value) is not dict or set(value) != CONFIG_KEYS:
        raise BambuBridgeConfigError("invalid_bambu_bridge_configuration")
    for key in CONFIG_KEYS:
        if type(value[key]) is not str or not value[key]:
            raise BambuBridgeConfigError("invalid_bambu_bridge_configuration")
    for key in ("executable", "plugin", "root", "cert_dir"):
        if not os.path.isabs(value[key]):
            raise BambuBridgeConfigError("invalid_bambu_bridge_configuration")
    for key in ("executable_sha256", "plugin_sha256"):
        if len(value[key]) != 64 or any(c not in "0123456789abcdef" for c in value[key]):
            raise BambuBridgeConfigError("invalid_bambu_bridge_configuration")
    return dict(value)


def sanitize_summary(summary):
    if type(summary) is not dict:
        return None
    return {k: v for k, v in summary.items() if k in SUMMARY_KEYS}


class BambuBridge:
    def __init__(self, config, *, clock=time.monotonic, popen=subprocess.Popen, verify=_sha256, sleep=time.sleep):
        self.config = parse_config(config)
        self.clock, self.popen, self.verify, self.sleep = clock, popen, verify, sleep
        self.lock = threading.Lock()
        self.stop_event = threading.Event()
        self.process = None
        self.thread = None
        self.state = {"running": False, "signed_in": None, "server_connected": False, "plugin_version": None,
                      "print_supported": False, "summary": None, "received": None, "last_error": None, "restarts": 0}
        self.print_listener = None   # bridge_print.BridgePrintJobs, set by the trusted launcher

    def argv(self):
        root = Path(self.config["root"])
        return [self.config["executable"], "--plugin", self.config["plugin"], "--config-dir", str(root / "login-config"),
                "--log-dir", str(root / "log"), "--cert-dir", self.config["cert_dir"], "--serial-file", str(root / "serial.txt")]

    def _verified(self):
        try:
            return (self.verify(self.config["executable"]) == self.config["executable_sha256"] and
                    self.verify(self.config["plugin"]) == self.config["plugin_sha256"])
        except OSError:
            return False

    def handle_line(self, line):
        """Apply one bridge output line. Unknown or malformed lines are ignored."""
        if len(line) > MAX_LINE:
            return
        try:
            event = json.loads(line)
        except ValueError:
            return
        if type(event) is not dict:
            return
        kind = event.get("event")
        listener = self.print_listener
        if listener is not None and (kind in PRINT_EVENTS or (kind == "error" and ("job_id" in event or "request_id" in event))):
            try:
                listener.handle_event(event)
            except Exception:
                pass
        with self.lock:
            if kind == "started":
                self.state["plugin_version"] = event.get("plugin_version") if type(event.get("plugin_version")) is str else None
                self.state["signed_in"] = event.get("signed_in") is True
                self.state["print_supported"] = event.get("print_supported") is True
            elif kind == "connection":
                self.state["server_connected"] = event.get("server_connected") is True
            elif kind == "status":
                summary = sanitize_summary(event.get("summary"))
                if summary is not None:
                    self.state["summary"] = summary
                    self.state["received"] = self.clock()
                    if listener is not None:
                        try:
                            listener.observe(summary)
                        except Exception:
                            pass
            elif kind == "error":
                code = event.get("code")
                self.state["last_error"] = code if type(code) is str and len(code) <= 64 and code.replace("_", "").isalnum() else "bridge_error"

    def snapshot(self):
        """Closed status shape for GET /v1/status. Age uses the controller's own receive time."""
        with self.lock:
            received = self.state["received"]
            return {
                "schema_version": 1,
                "source": "bambu_network_library",
                "running": self.state["running"],
                "signed_in": self.state["signed_in"],
                "server_connected": self.state["server_connected"],
                "plugin_version": self.state["plugin_version"],
                "status_age_seconds": None if received is None else round(max(0.0, self.clock() - received), 3),
                "summary": self.state["summary"],
                "last_error": self.state["last_error"],
                "control_commands": False,
                "print_supported": self.state["print_supported"] and self.print_listener is not None,
            }

    def _run_once(self):
        if not self._verified():
            with self.lock:
                self.state["last_error"] = "bridge_files_changed"
            return
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": os.environ.get("HOME", ""), "LC_ALL": "C"}
        process = self.popen(self.argv(), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             env=env, text=True, bufsize=1)
        with self.lock:
            self.process = process
            self.state["running"] = True
        try:
            for line in process.stdout:
                if self.stop_event.is_set():
                    break
                self.handle_line(line)
        finally:
            with self.lock:
                self.state["running"] = False
                self.state["server_connected"] = False
                self.state["print_supported"] = False
                self.process = None
            if self.print_listener is not None:
                self.print_listener.bridge_stopped()
            if process.poll() is None:
                try:
                    process.stdin.write('{"cmd":"shutdown"}\n'); process.stdin.flush()
                    process.wait(timeout=5)
                except (OSError, ValueError, subprocess.TimeoutExpired):
                    process.kill()

    def _loop(self):
        attempt = 0
        while not self.stop_event.is_set():
            started = self.clock()
            self._run_once()
            if self.stop_event.is_set():
                break
            attempt = 0 if self.clock() - started > 120 else attempt + 1
            with self.lock:
                self.state["restarts"] += 1
            self.stop_event.wait(BACKOFF_SECONDS[min(attempt, len(BACKOFF_SECONDS) - 1)])

    def start(self):
        self.thread = threading.Thread(target=self._loop, name="studio-bambu-bridge", daemon=True)
        self.thread.start()

    def request(self, name):
        """Only read requests may be written to the bridge."""
        if name not in ("get_status", "refresh"):
            raise ValueError("unsupported_bridge_request")
        with self.lock:
            process = self.process
        if process is None:
            return False
        try:
            process.stdin.write(json.dumps({"cmd": name}) + "\n"); process.stdin.flush()
            return True
        except (OSError, ValueError):
            return False

    def send_command(self, command):
        """Print-job commands, written only by the durable print ledger."""
        if type(command) is not dict or command.get("cmd") not in PRINT_COMMANDS:
            raise ValueError("unsupported_bridge_request")
        with self.lock:
            process = self.process
        if process is None:
            return False
        try:
            process.stdin.write(json.dumps(command) + "\n"); process.stdin.flush()
            return True
        except (OSError, ValueError):
            return False

    def shutdown(self, timeout=6):
        self.stop_event.set()
        with self.lock:
            process = self.process
        if process is not None:
            try:
                process.stdin.write('{"cmd":"shutdown"}\n'); process.stdin.flush()
            except (OSError, ValueError):
                pass
        if self.thread is not None:
            self.thread.join(timeout=timeout)
        return self.thread is None or not self.thread.is_alive()
