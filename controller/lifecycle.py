"""Conservative lifecycle guardian for an already qualified local controller.

This module never calls the worker, submits a command, grants authority, repairs
state, or signals a server. Its default is observation/adoption only. Restart is
an explicit, sealed deployment policy, not a response to an unhealthy listener.
The manifest and all referenced credentials remain in protected local storage.
"""
import argparse
import datetime
import fcntl
import hashlib
import http.client
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import signal
import sqlite3
import ssl
import stat
import subprocess
import time
import uuid


class LifecycleError(Exception):
    """Only fixed diagnostic codes escape to the console; never private values."""


class ProcessInspectionDeferred(Exception):
    """An OS observation timed out; it proves neither presence nor absence."""


def reject(code):
    raise LifecycleError(code)


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def json_object(raw):
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                reject("invalid_json")
            result[key] = value
        return result
    try:
        result = json.loads(raw, object_pairs_hook=pairs,
                            parse_constant=lambda _: reject("invalid_json"))
        if not isinstance(result, dict):
            reject("invalid_json")
        return result
    except (ValueError, TypeError, UnicodeError, RecursionError):
        reject("invalid_json")


def exact_path(value):
    if not isinstance(value, str) or "\x00" in value:
        reject("invalid_path")
    path = Path(value)
    if not path.is_absolute() or path.resolve(strict=True) != path:
        reject("invalid_path")
    return path


def read_file(path, *, private=False, maximum=16 * 1024 * 1024):
    path = exact_path(str(path))
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(fd, "rb") as source:
        before = os.fstat(source.fileno())
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or
                before.st_nlink != 1 or before.st_size > maximum or
                (private and stat.S_IMODE(before.st_mode) != 0o600) or
                (not private and before.st_mode & 0o022)):
            reject("unsafe_file")
        raw = source.read(maximum + 1)
        after = os.fstat(source.fileno())
        fields = lambda s: (s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns)
        if len(raw) > maximum or fields(before) != fields(after):
            reject("file_changed_during_read")
        return raw


def digest_file(path, *, private=False, maximum=256 * 1024 * 1024):
    path = exact_path(str(path))
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(fd, "rb") as source:
        before = os.fstat(source.fileno())
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or
                before.st_nlink != 1 or before.st_size > maximum or
                (private and stat.S_IMODE(before.st_mode) != 0o600) or
                (not private and before.st_mode & 0o022)):
            reject("unsafe_file")
        h = hashlib.sha256(); total = 0
        while True:
            chunk = source.read(1024 * 1024)
            if not chunk: break
            total += len(chunk)
            if total > maximum: reject("file_changed_during_read")
            h.update(chunk)
        after = os.fstat(source.fileno())
        fields = lambda z: (z.st_dev, z.st_ino, z.st_size, z.st_mtime_ns, z.st_ctime_ns, z.st_mode, z.st_uid, z.st_nlink)
        if fields(before) != fields(after) or total != before.st_size:
            reject("file_changed_during_read")
        return h.hexdigest()


def private_directory(path):
    path = exact_path(str(path))
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or
            stat.S_IMODE(info.st_mode) != 0o700):
        reject("unsafe_private_directory")
    return path


def moment(value):
    try:
        parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            reject("invalid_expiry")
        result = parsed.timestamp()
        if not math.isfinite(result):
            reject("invalid_expiry")
        return result
    except (ValueError, TypeError, AttributeError, OverflowError):
        reject("invalid_expiry")


class Policy:
    REQUIRED = {"schema_version", "source_root", "interpreter", "source_files", "files",
                "config", "worker_config", "state", "cert", "key", "grant", "bind", "port",
                "tls_host", "controller_id", "certificate_pin", "original_job_id",
                "original_job_sha256", "allow_start", "poll_seconds", "start_grace_seconds",
                "max_start_attempts", "backoff_seconds", "stable_seconds"}

    def __init__(self, manifest):
        self._verified_at = None
        self._verified_metadata = None
        self._verified_ancestors = None
        self._ancestor_paths = None
        self._critical_files = None
        self._critical_paths = None
        self.manifest_path = exact_path(str(manifest))
        private_directory(self.manifest_path.parent)
        raw = read_file(self.manifest_path, private=True, maximum=1024 * 1024)
        self.manifest_sha256 = digest(raw)
        self.data = json_object(raw)
        d = self.data
        schema = d.get("schema_version")
        extra = ({"startup_recovery"} if schema in (2, 3, 4) else set())
        if schema in (3, 4):
            extra.add("actuation_policy")
        if (type(schema) is not int or schema not in (1, 2, 3, 4) or
                set(d) != self.REQUIRED | extra or
                (schema in (2, 3, 4) and d["startup_recovery"] != "quarantine_pending") or
                (schema == 3 and d["actuation_policy"] != "paired_print_only") or
                (schema == 4 and d["actuation_policy"] != "paired_print_and_motion")):
            reject("invalid_manifest")
        if type(d["allow_start"]) is not bool:
            reject("invalid_manifest")
        for key, minimum, maximum in (("port", 1024, 65535), ("poll_seconds", 1, 60),
                                     ("start_grace_seconds", 1, 120), ("max_start_attempts", 1, 5),
                                     ("backoff_seconds", 1, 60), ("stable_seconds", 30, 3600)):
            if type(d[key]) is not int or not minimum <= d[key] <= maximum:
                reject("invalid_manifest")
        address = ipaddress.ip_address(d["bind"])
        if (address.version != 4 or not (address.is_private or address.is_loopback) or
                address.is_unspecified or address.is_multicast or str(address) != d["bind"]):
            reject("unsafe_bind")
        if not isinstance(d["tls_host"], str) or re.fullmatch(r"[A-Za-z0-9.-]{1,253}", d["tls_host"]) is None:
            reject("invalid_manifest")
        for key in ("controller_id", "original_job_id"):
            if str(uuid.UUID(d[key])) != d[key]:
                reject("invalid_manifest")
        for key in ("certificate_pin", "original_job_sha256"):
            if not isinstance(d[key], str) or re.fullmatch(r"[a-f0-9]{64}", d[key]) is None:
                reject("invalid_manifest")
        if not isinstance(d["files"], dict) or not isinstance(d["source_files"], dict) or not d["source_files"]:
            reject("invalid_manifest")
        for table in (d["files"], d["source_files"]):
            for name, seal in table.items():
                exact_path(name)
                if not isinstance(seal, dict) or set(seal) != {"sha256", "private"} or type(seal["private"]) is not bool or not isinstance(seal["sha256"], str) or re.fullmatch(r"[a-f0-9]{64}", seal["sha256"]) is None:
                    reject("invalid_manifest")
        self.source_root = exact_path(d["source_root"])
        if not self.source_root.is_dir():
            reject("invalid_manifest")
        for name in d["source_files"]:
            if not Path(name).is_relative_to(self.source_root):
                reject("invalid_manifest")
        for key in ("interpreter", "config", "worker_config", "cert", "key"):
            path = str(exact_path(d[key]))
            if path not in d["files"] or (key != "interpreter" and d["files"][path]["private"] is not True):
                reject("unsealed_file")
        # Legacy owner grants rotate independently during supervised use. Their path,
        # permissions and expiry are checked at restart admission; they are not
        # immutable configuration and never stop a healthy adopted process.
        # Schema3 retains the expired file as history, but does not wire it into
        # the server. Only a fresh paired-app confirmation can create authority.
        exact_path(d["grant"])
        if d["grant"] in d["files"]:
            reject("dynamic_authority_must_not_be_sealed")
        self.state = private_directory(d["state"])
        self.motion_policy = None
        self.argv = [d["interpreter"], "-S", "-B", "-m", "controller.server.supervised_server"]
        for key, flag in (("config", "config"), ("worker_config", "worker-config"), ("state", "state"),
                          ("cert", "cert"), ("key", "key"), ("bind", "bind"), ("port", "port")):
            self.argv.extend(["--" + flag, str(d[key])])

    def verify(self):
        d = self.data
        if digest(read_file(self.manifest_path, private=True, maximum=1024 * 1024)) != self.manifest_sha256:
            reject("manifest_changed")
        actual = set()
        for path in self.source_root.rglob("*"):
            if path.is_symlink():
                reject("source_changed")
            if path.is_file():
                actual.add(str(path))
        if actual != set(d["source_files"]):
            reject("source_changed")
        for table in (d["source_files"], d["files"]):
            for name, seal in table.items():
                if digest_file(name, private=seal["private"], maximum=256 * 1024 * 1024) != seal["sha256"]:
                    reject("sealed_file_changed")
        private_directory(self.state)
        private_directory(Path(d["config"]).parent)
        private_directory(Path(d["worker_config"]).parent)

    def _metadata(self):
        private_directory(self.manifest_path.parent)
        paths = [self.manifest_path, self.source_root, self.state, Path(self.data["config"]).parent,
                 Path(self.data["worker_config"]).parent]
        if self._critical_paths is None:
            names = set(self.data["source_files"]) | set(self.data["files"])
            paths += [Path(name) for name in sorted(names)]
        else:
            paths += self._critical_paths
        values = []
        for path in paths:
            info = path.lstat()
            # State contains mutable SQLite/WAL and job files. Its identity and
            # security attributes remain protected without treating normal
            # directory-content churn as an immutable source change.
            mutable_state_only = path == self.state and path not in (
                self.source_root, self.manifest_path.parent, Path(self.data["config"]).parent,
                Path(self.data["worker_config"]).parent)
            content = None if mutable_state_only else (info.st_size, info.st_mtime_ns, info.st_ctime_ns)
            links = None if mutable_state_only else info.st_nlink
            values.append((str(path), info.st_dev, info.st_ino, content,
                           info.st_mode, info.st_uid, links))
        return tuple(values)

    def _configure_critical_files(self, worker, link):
        if self._critical_files is not None:
            return
        # The initial complete verification and consumed sealed configuration
        # precede deriving any reduced scan list. Refuse a changed bootstrap.
        if self._verified_metadata != self._metadata():
            reject("file_changed_during_read")
        critical = {self.data[key] for key in ("interpreter", "config", "worker_config", "cert", "key")}
        critical.add(worker["executable"])
        if link is not None: critical.add(link["executable"])
        if self.data["schema_version"] == 4:
            critical.add(worker["reports"]["executable"])
            critical.add(worker["motion"]["qualification_path"])
        bridge = worker.get("bambu_bridge")
        if bridge is not None:
            if type(bridge) is not dict:
                critical = set(self.data["files"])
                bridge = {}
            for key in ("executable", "plugin"):
                path, expected = bridge.get(key), bridge.get(key + "_sha256")
                seal = self.data["files"].get(path) if type(path) is str else None
                if seal is None or seal["sha256"] != expected:
                    # Existing bridge qualification is not strengthened by
                    # this optimization; retain the full per-poll scan.
                    critical = set(self.data["files"])
                    break
                critical.add(path)
        # Project the already verified complete snapshot onto the reduced
        # selection; never adopt fresh unchecked metadata as the baseline.
        full = {entry[0]: entry for entry in self._verified_metadata}
        self._critical_files = frozenset(critical)
        self._critical_paths = tuple(Path(name) for name in sorted(set(self.data["source_files"]) | critical))
        reduced = self._metadata()
        if (any(full.get(entry[0]) != entry for entry in reduced) or
                self._ancestor_identity() != self._verified_ancestors):
            reject("file_changed_during_read")
        self._verified_metadata = tuple(full[entry[0]] for entry in reduced)

    def _ancestor_identity(self):
        if self._ancestor_paths is None:
            paths = [self.manifest_path, self.source_root, self.state]
            paths += [Path(name) for table in (self.data["source_files"], self.data["files"]) for name in table]
            # Full verification still resolves every path; cache only the unique
            # ancestor names, and lstat every component on each subsequent poll.
            self._ancestor_paths = tuple(sorted({parent for path in paths for parent in path.parents}, key=str))
        values = []
        for path in self._ancestor_paths:
            info = path.lstat()
            if not stat.S_ISDIR(info.st_mode): reject("invalid_path")
            values.append((str(path), info.st_dev, info.st_ino, info.st_mode, info.st_uid))
        return tuple(values)

    def _verify_if_due(self):
        now = time.monotonic()
        try:
            ancestors = self._ancestor_identity()
            before = self._metadata()
            if self._verified_ancestors is not None and ancestors != self._verified_ancestors:
                reject("unsafe_path_ancestor_changed")
        except OSError:
            # Preserve the original verification's classified rejection.
            self.verify()
            raise
        if (self._verified_at is None or now < self._verified_at or now - self._verified_at >= 50 or
                before != self._verified_metadata):
            self.verify()
            after = self._metadata()
            if before != after: reject("file_changed_during_read")
            if ancestors != self._ancestor_identity(): reject("unsafe_path_ancestor_changed")
            self._verified_metadata = after
            self._verified_ancestors = ancestors
            self._verified_at = now

    def configuration(self):
        self._verify_if_due()
        d = self.data
        config_raw = read_file(d["config"], private=True, maximum=4096)
        worker_raw = read_file(d["worker_config"], private=True, maximum=4096)
        if (digest(config_raw) != d["files"][d["config"]]["sha256"] or
                digest(worker_raw) != d["files"][d["worker_config"]]["sha256"]):
            reject("sealed_file_changed")
        config = json_object(config_raw)
        worker = json_object(worker_raw)
        if config.get("controller_id") != d["controller_id"] or type(config.get("api_version")) is not int or config["api_version"] != 1 or not isinstance(config.get("bearer_token"), str) or re.fullmatch(r"[A-Za-z0-9_-]{43}", config["bearer_token"]) is None:
            reject("invalid_private_configuration")
        if (worker.get("adapter") != "connect" or worker.get("lamp_control_qualified", False) is not False or
                worker.get("executable") not in d["files"] or
                worker.get("executable_sha256") != d["files"][worker["executable"]]["sha256"]):
            reject("unqualified_worker")
        if d["schema_version"] in (3, 4):
            required = ("paired_print_confirmation", "supervised_dispatch_authorize",
                        "supervised_print_qualified", "prepare_print_qualified", "review_observation_qualified")
            if (any(worker.get(key) is not True for key in required) or
                    "supervised_print_authorization_file" in worker):
                reject("unqualified_worker")
            enrolled = worker.get("enrolled_app_instance_id")
            try:
                if not isinstance(enrolled, str) or str(uuid.UUID(enrolled)) != enrolled:
                    reject("unqualified_worker")
            except (ValueError, AttributeError):
                reject("unqualified_worker")
        elif (worker.get("paired_print_confirmation", False) is not False or
              worker.get("supervised_print_authorization_file") != d["grant"]):
            reject("unqualified_worker")
        if d["schema_version"] == 4:
            self.motion_policy = self._motion_configuration(worker)
        elif "motion" in worker and (type(worker["motion"]) is not dict or
                set(worker["motion"]) != {"enabled"} or worker["motion"]["enabled"] is not False):
            # A new sealed policy is required even before a report arrives and
            # the runtime begins advertising movement. No implicit upgrade.
            reject("unqualified_worker")
        link = self._lan_print_configuration(worker)
        if "camera_h264_qualified_sha256" in worker:
            pin = worker["camera_h264_qualified_sha256"]
            if (type(pin) is not str or re.fullmatch(r"[0-9a-f]{64}", pin) is None or
                    link is None or link.get("enabled") is not True or pin != link.get("executable_sha256")):
                reject("unqualified_camera_configuration")
        certificate = read_file(d["cert"], private=True, maximum=16384).decode("ascii")
        if digest(ssl.PEM_cert_to_DER_cert(certificate)) != d["certificate_pin"]:
            reject("certificate_changed")
        self._configure_critical_files(worker, link)
        return config

    def _lan_print_configuration(self, worker):
        """Optional printer-link helper pin {enabled, executable, executable_sha256, root}.

        Absent, or enabled=false, grants nothing and needs nothing sealed: the
        server launches no helper and refuses every LAN print. Enabled, the
        helper executable must be sealed in this manifest at the pinned hash,
        its install root must be private, and the printer a private IPv4. Self-
        contained like _motion_configuration: no server import or helper launch.
        """
        if "lan_print" not in worker:
            return None
        try:
            value = worker["lan_print"]
            paths = ("executable", "root")
            if (type(value) is not dict or set(value) != {"enabled", "executable", "executable_sha256", "root"} or
                    type(value["enabled"]) is not bool or
                    any(type(value[k]) is not str or not value[k] or "\x00" in value[k] or not Path(value[k]).is_absolute() or
                        os.path.normpath(value[k]) != value[k] for k in paths) or
                    type(value["executable_sha256"]) is not str or re.fullmatch(r"[0-9a-f]{64}", value["executable_sha256"]) is None or
                    Path(value["executable"]) == Path(value["root"]) or
                    not Path(value["executable"]).is_relative_to(Path(value["root"]))):
                reject("unqualified_lan_print")
            if value["enabled"] is not True:
                return None
            seal = self.data["files"].get(str(exact_path(value["executable"])))
            if seal is None or seal["sha256"] != value["executable_sha256"]:
                reject("unsealed_lan_print_helper")
            private_directory(value["root"])
            reports = worker.get("reports")
            if type(reports) is not dict or reports.get("enabled") is not True or type(reports.get("host")) is not str:
                reject("unqualified_lan_print")
            host = ipaddress.ip_address(reports["host"])
            if (host.version != 4 or str(host) != reports["host"] or
                    not any(host in ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))):
                reject("unqualified_lan_print")
            serial = worker.get("expectedPrinterSerial")
            if type(serial) is not str or re.fullmatch(r"[A-Z0-9]{10,32}", serial) is None:
                reject("unqualified_lan_print")
            return dict(value)
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            reject("unqualified_lan_print")

    def _motion_configuration(self, worker):
        # The installed guardian is a standalone -I -S -B script. Keep this
        # sealed-policy check self-contained; never import/construct a server,
        # report subscriber or worker merely to validate startup metadata.
        try:
            required = {"executable", "application", "executable_sha256", "printer_id", "printer_label", "adapter", "expectedPrinterSerial",
                        "prepare_print_qualified", "stage_root", "review_observation_qualified", "supervised_print_qualified",
                        "enrolled_app_instance_id", "supervised_dispatch_authorize", "paired_print_confirmation", "reports", "motion"}
            optional = {"storage_budget_bytes", "free_space_reserve_bytes", "device_recovery_qualified", "lamp_application", "lamp_control_qualified",
                        "bambu_bridge", "bambu_bridge_print", "lan_print", "camera_h264_qualified_sha256"}
            if (not required <= set(worker) or set(worker) - required - optional or
                    type(worker["expectedPrinterSerial"]) is not str or re.fullmatch(r"[A-Z0-9]{10,32}", worker["expectedPrinterSerial"]) is None or
                    type(worker.get("device_recovery_qualified", False)) is not bool or
                    any(type(worker[k]) is not int or worker[k] <= 0 for k in ("storage_budget_bytes", "free_space_reserve_bytes") if k in worker)):
                reject("unqualified_motion_configuration")
            if "bambu_bridge" in worker:
                # Read-only status bridge: exact keys, absolute paths, pinned hashes.
                bridge = worker["bambu_bridge"]
                keys = {"executable", "executable_sha256", "plugin", "plugin_sha256", "root", "cert_dir"}
                if (type(bridge) is not dict or set(bridge) != keys or any(type(v) is not str for v in bridge.values()) or
                        any(not Path(bridge[k]).is_absolute() for k in ("executable", "plugin", "root", "cert_dir")) or
                        any(re.fullmatch(r"[0-9a-f]{64}", bridge[k]) is None for k in ("executable_sha256", "plugin_sha256"))):
                    reject("unqualified_motion_configuration")
            if "bambu_bridge_print" in worker and (worker["bambu_bridge_print"] is not True or "bambu_bridge" not in worker):
                # Explicit opt-in for sending print jobs through the bridge.
                reject("unqualified_motion_configuration")
            for key in ("application", "lamp_application"):
                if key in worker:
                    app = exact_path(worker[key])
                    if not app.is_dir() or app.suffix != ".app": reject("unqualified_motion_configuration")
            if type(worker["stage_root"]) is not str or not Path(worker["stage_root"]).is_absolute():
                reject("unqualified_motion_configuration")
            private_directory(worker["stage_root"])
            reports, motion = worker["reports"], worker["motion"]
            report_keys = {"enabled", "executable", "executable_sha256", "host", "request_initial_status"}
            motion_keys = {"enabled", "application", "qualification_path", "qualification_sha256", "state_root"}
            if (type(reports) is not dict or set(reports) not in (report_keys, report_keys | {"status_refresh_seconds"}) or
                    reports["enabled"] is not True or type(reports["request_initial_status"]) is not bool or type(reports["host"]) is not str or
                    type(motion) is not dict or set(motion) != motion_keys or motion["enabled"] is not True):
                reject("unqualified_motion_configuration")
            if "status_refresh_seconds" in reports and (reports["request_initial_status"] is not True or
                    type(reports["status_refresh_seconds"]) is not int or not 3 <= reports["status_refresh_seconds"] <= 300):
                reject("unqualified_motion_configuration")
            host = ipaddress.ip_address(reports["host"])
            if host.is_loopback or host.is_multicast or host.is_unspecified or not (host.is_private or host.is_link_local):
                reject("unqualified_motion_configuration")
            for path_key, sha_key, value, private in (
                    ("executable", "executable_sha256", reports, None),
                    ("qualification_path", "qualification_sha256", motion, True)):
                path = str(exact_path(value[path_key]))
                seal = self.data["files"].get(path)
                if (seal is None or seal["sha256"] != value[sha_key] or
                        (private is True and seal["private"] is not True)):
                    reject("unsealed_motion_file")
            application = exact_path(motion["application"])
            if not application.is_dir() or application.suffix != ".app": reject("unqualified_motion_configuration")
            private_directory(motion["state_root"])
            raw = read_file(motion["qualification_path"], private=True, maximum=65536)
            if digest(raw) != motion["qualification_sha256"]: reject("unsealed_motion_file")
            qualification = json_object(raw)
            allowed = {"home"} | {axis + sign + str(step) for axis in "xyz" for sign in ("Minus", "Plus") for step in (1, 10)}
            targets = qualification.get("targets")
            if (type(qualification.get("schemaVersion")) is not int or qualification["schemaVersion"] != 1 or
                    qualification.get("approvedForInput") is not True or qualification.get("applicationVersion") != "02.08.02.61" or
                    type(qualification.get("qualificationID")) is not str or str(uuid.UUID(qualification["qualificationID"])) != qualification["qualificationID"].lower() or
                    any(type(qualification.get(k)) not in (int, float) or not math.isfinite(qualification[k]) or not low <= qualification[k] <= 4096
                        for k, low in (("windowWidth", 800), ("windowHeight", 600))) or
                    type(qualification.get("serialNavigation")) is not dict or
                    set(qualification["serialNavigation"]) != {"updateBounds", "updatePoint", "statusBounds", "statusPoint", "serialBounds"} or
                    type(targets) is not list or not 1 <= len(targets) <= 13 or
                    any(type(t) is not dict or type(t.get("key")) is not str or t["key"] not in allowed for t in targets) or
                    len({t["key"] for t in targets}) != len(targets) or
                    (any(t["key"] == "home" for t in targets) and type(qualification.get("homeDialog")) is not dict)):
                reject("unqualified_motion_configuration")
            # Full layout/foreground/serial validation remains with the pinned
            # real worker; metadata parsing is not a layout qualification.
            for key in ("printer_id", "printer_label"):
                value = worker[key]
                if type(value) is not str or not value or len(value) > 128 or value != value.strip() or any(ord(c) < 32 for c in value):
                    reject("unqualified_motion_configuration")
            return {"targets": frozenset(t["key"] for t in targets), "printer_id": worker["printer_id"],
                    "serial_sha256": digest(worker["expectedPrinterSerial"].encode())}
        except (OSError, ValueError, TypeError, KeyError, RuntimeError, AttributeError, OverflowError):
            reject("unqualified_motion_configuration")

    def validate_motion_health(self, status):
        """Validate enabled movement against sealed targets, never enable it."""
        if self.motion_policy is None:
            self.configuration()
        expected = self.motion_policy
        capabilities = status["capabilities"]
        if not (capabilities.get("home") or capabilities.get("jog")):
            return  # Waiting for reports/selection does not make startup unhealthy.
        try:
            value = status["motion_control"]
            keys = {"schema_version", "printer_id", "serial_sha256", "adapter_session_id", "provider_id",
                    "selection_generation", "hardware_generation", "revision", "snapshot_id", "observed_at",
                    "home_flags", "idle", "upgrading", "actions"}
            actions = {"home"} | {axis + sign + str(step) for axis in "xyz" for sign in ("Minus", "Plus") for step in (1, 10)}
            now = time.time()
            if (type(value) is not dict or set(value) != keys or type(value["schema_version"]) is not int or value["schema_version"] != 1 or
                    value["printer_id"] != expected["printer_id"] or value["serial_sha256"] != expected["serial_sha256"] or
                    value["idle"] is not True or value["upgrading"] is not False or
                    not 0 <= now - moment(value["observed_at"]) <= 15 or
                    any(type(value[k]) is not int or not 0 <= value[k] < 2**53 for k in ("selection_generation", "hardware_generation", "revision")) or
                    any(type(value[k]) is not str or str(uuid.UUID(value[k])) != value[k] for k in ("adapter_session_id", "provider_id", "snapshot_id")) or
                    type(value["actions"]) is not dict or set(value["actions"]) != actions or
                    any(type(v) is not bool for v in value["actions"].values())):
                reject("physical_capability_enabled")
            active = {key for key, enabled in value["actions"].items() if enabled}
            home = value["home_flags"]
            if (not active <= expected["targets"] or
                    (home is not None and (type(home) is not int or not 0 <= home <= 7)) or
                    (capabilities["home"] and "home" not in active) or
                    (capabilities["jog"] and not active - {"home"}) or
                    any(home is None or not home & {"x": 1, "y": 2, "z": 4}[key[0]] for key in active - {"home"})):
                reject("physical_capability_enabled")
            worker, printer = status["worker"], status["printer"]
            proof = printer["identity"]
            heartbeat = worker["heartbeat_age_seconds"]
            if (worker["connected"] is not True or type(heartbeat) not in (int, float) or not math.isfinite(heartbeat) or not 0 <= heartbeat <= 15 or
                    printer["id"] != expected["printer_id"] or printer["state"] not in ("idle", "unknown") or
                    not -5 <= now - moment(printer["observed_at"]) <= 30 or
                    type(proof) is not dict or set(proof) != {"schema_version", "serial_sha256", "source"} or
                    type(proof["schema_version"]) is not int or proof["schema_version"] != 1 or
                    proof["serial_sha256"] != expected["serial_sha256"] or
                    # The report stream may name the printer when Bambu Connect's
                    # window cannot be read (owner's decision, 11 Nov 2026).
                    proof["source"] not in ("connect_selected_device_ui", "connect_about_ui", "connect_print_review_ui", "lan_authenticated_mqtt")):
                reject("physical_capability_enabled")
        except (LifecycleError, ValueError, TypeError, KeyError, AttributeError, OverflowError):
            reject("physical_capability_enabled")

    def admission(self, wall):
        config = self.configuration()
        d = self.data
        grant = json_object(read_file(d["grant"], private=True, maximum=16384))
        if moment(grant.get("expires_at")) >= wall:
            reject("owner_authority_active")
        db_path = exact_path(str(self.state / "jobs.sqlite3"))
        read_file(db_path, private=True, maximum=256 * 1024 * 1024)
        # mode=ro observes existing WAL state. No ControllerService constructor,
        # schema initialization, expiration, recovery or reconciliation is run.
        db = sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True, timeout=1)
        try:
            db.execute("PRAGMA query_only=ON")
            db.execute("BEGIN")
            pending = db.execute("SELECT kind,state FROM jobs WHERE state IN ('accepted','awaiting_execution','running')").fetchall()
            if pending:
                # Schema2/3 separately qualify the existing
                # server's synchronous _recover_startup_jobs transaction. That
                # transaction quarantines every old queue/claim BEFORE worker
                # startup; it never replays a command. Admission remains read
                # only and does not itself repair, classify or expire a row.
                if d.get("startup_recovery") != "quarantine_pending":
                    reject("pending_work")
                known = {"refresh_status", "jog", "home", "ams_dry_start", "ams_dry_stop",
                         "prepare_print", "print", "set_chamber_light", "pause_print", "resume_print", "cancel_print"}
                if any(kind not in known for kind, _state in pending):
                    reject("pending_work_unqualified")
            db.row_factory = sqlite3.Row
            row = db.execute("SELECT * FROM jobs WHERE id=?", (d["original_job_id"],)).fetchone()
            if row is None or row["kind"] != "print" or row["state"] != "uncertain" or digest(canonical(dict(row))) != d["original_job_sha256"]:
                reject("original_job_changed")
        finally:
            db.close()
        return config


class MacOperations:
    """All OS mutations are confined to starting the exact sealed argv."""
    def __init__(self, policy):
        self.policy = policy

    @staticmethod
    def run(argv, *, absence=False):
        try:
            result = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True,
                                    text=True, timeout=5, env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"})
        except subprocess.TimeoutExpired:
            raise ProcessInspectionDeferred() from None
        if result.returncode and not (absence and result.returncode == 1 and not result.stdout and not result.stderr):
            reject("process_inspection_failed")
        return result.stdout.strip()

    def _integrity_checkpoint(self):
        last = self.policy._verified_at
        now = time.monotonic()
        if last is None or now < last or now - last >= 50:
            self.policy._verify_if_due()

    def _inspect(self, argv, *, absence=False):
        self._integrity_checkpoint()
        try:
            return self.run(argv, absence=absence)
        finally:
            self._integrity_checkpoint()

    def listeners(self):
        raw = self._inspect(["/usr/sbin/lsof", "-nP", "-t", "-iTCP:" + str(self.policy.data["port"]), "-sTCP:LISTEN"], absence=True)
        return sorted(set(int(value) for value in raw.split()))

    def identity(self, pid):
        raw = self._inspect(["/bin/ps", "-p", str(pid), "-o", "lstart=", "-o", "command="])
        if len(raw) < 26:
            reject("process_identity_unavailable")
        started, command = raw[:24], raw[24:].strip()
        cwd = self._inspect(["/usr/sbin/lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"])
        paths = [line[1:] for line in cwd.splitlines() if line.startswith("n")]
        if paths != [str(self.policy.source_root)] or command != " ".join(self.policy.argv):
            reject("foreign_listener")
        return (pid, started, command, paths[0])

    def pending_server(self):
        raw = self._inspect(["/bin/ps", "-ax", "-o", "pid=", "-o", "command="])
        expected = " ".join(self.policy.argv)
        for line in raw.splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) != 2:
                continue
            command = parts[1]
            if command == expected:
                return True
            if (" -m controller.server.supervised_server " in command and
                    " --state " + str(self.policy.state) + " " in command):
                reject("conflicting_server_process")
        return False

    def healthy(self, config):
        d = self.policy.data
        if not hasattr(ssl, "VERIFY_X509_PARTIAL_CHAIN"):
            # The enrolled certificate is trusted as an exact leaf, not a CA.
            # Do not replace that trust model or disable chain verification to
            # accommodate Xcode's older Python/OpenSSL client runtime.
            reject("tls_runtime_unsupported")
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.load_verify_locations(cafile=d["cert"])
        context.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        connection = http.client.HTTPSConnection(d["tls_host"], d["port"], timeout=5, context=context)
        try:
            values = []
            for path in ("/v1/health", "/v1/status"):
                # HTTP/1.0/Connection:close may reconnect between the two GETs.
                # Check each actual TLS connection before sending its bearer.
                if connection.sock is None:
                    self._integrity_checkpoint()
                    connection.connect()
                    self._integrity_checkpoint()
                    if digest(connection.sock.getpeercert(binary_form=True)) != d["certificate_pin"]:
                        reject("foreign_endpoint")
                self._integrity_checkpoint()
                connection.request("GET", path, headers={"Authorization": "Bearer " + config["bearer_token"], "Accept": "application/json"})
                self._integrity_checkpoint()
                response = connection.getresponse()
                self._integrity_checkpoint()
                raw = response.read(1024 * 1024 + 1)
                self._integrity_checkpoint()
                if response.status != 200 or len(raw) > 1024 * 1024:
                    reject("endpoint_unavailable")
                value = json_object(raw)
                if value.get("controller_id") != d["controller_id"] or type(value.get("api_version")) is not int or value["api_version"] != 1:
                    reject("foreign_endpoint")
                values.append(value)
            capabilities = values[1].get("capabilities")
            physical = {"jog", "home", "ams_dry_start", "ams_dry_stop", "print", "set_chamber_light"}
            nonactuating = {"refresh_status", "prepare_print", "supervised_print_check", "supervised_dispatch_authorize",
                            "camera", "camera_h264_live", "print_notifications"}
            if d["schema_version"] in (3, 4):
                # The feature allows fresh, exact-job consent, never a generic
                # command or recovery of authority from a previous process.
                nonactuating.add("paired_print_confirmation")
            if d["schema_version"] == 4:
                nonactuating.update(("home", "jog"))
            if (not isinstance(capabilities, dict) or not physical <= set(capabilities) or
                    any(type(v) is not bool or (v and k not in nonactuating) for k, v in capabilities.items()) or
                    (d["schema_version"] in (3, 4) and capabilities.get("paired_print_confirmation") is not True)):
                reject("physical_capability_enabled")
            if d["schema_version"] == 4:
                self.policy.validate_motion_health(values[1])
            return True
        finally:
            connection.close()

    def launch(self):
        env = {key: os.environ[key] for key in ("HOME", "USER", "LOGNAME", "TMPDIR") if key in os.environ}
        env.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL="C", PYTHONPATH=str(self.policy.source_root), PYTHONDONTWRITEBYTECODE="1")
        # Never inherit shell startup hooks, PYTHONINSPECT or arbitrary DYLD vars.
        log_path = self.policy.manifest_path.parent / "server-runtime.log"
        fd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600)
        try:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or
                    info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600):
                reject("unsafe_runtime_log")
            return subprocess.Popen(self.policy.argv, cwd=self.policy.source_root, env=env,
                                    stdin=subprocess.DEVNULL, stdout=fd, stderr=subprocess.STDOUT,
                                    start_new_session=True, close_fds=True)
        finally:
            os.close(fd)


class Guardian:
    def __init__(self, policy, operations):
        self.policy, self.operations = policy, operations
        self.child = None
        self.child_started = None
        self.missing_since = None
        self.stable_since = None
        self.last_identity = None
        self.attempts = 0
        self.next_attempt = 0
        self.stopped = False

    def stop(self):
        # Stopping/unloading the guardian never kills a server, adopted or owned.
        self.stopped = True

    def step(self, now, wall):
        try:
            return self._step(now, wall)
        except ProcessInspectionDeferred:
            # Unknown process state cannot authorize a launch or count toward
            # stable uptime/absence. Keep child ownership and attempt limits.
            self.stable_since = None
            self.missing_since = None
            return {"state": "observation_deferred", "code": "process_inspection_timed_out",
                    "start_attempts": self.attempts}

    def _step(self, now, wall):
        if self.stopped:
            return {"state": "stopped", "start_attempts": self.attempts}
        config = self.policy.configuration()
        d, ops = self.policy.data, self.operations
        if self.child is not None and self.child.poll() is not None:
            self.child = None
            self.next_attempt = now + min(60, d["backoff_seconds"] * 2 ** max(0, self.attempts - 1))
            self.stable_since = None
        listeners = ops.listeners()
        if listeners:
            if len(listeners) != 1:
                reject("multiple_listeners")
            identity = ops.identity(listeners[0])
            if self.last_identity is not None and identity[0] == self.last_identity[0] and identity != self.last_identity:
                reject("process_identity_changed")
            health_code = None
            try:
                ops.healthy(config)
            except LifecycleError as error:
                if str(error) != "physical_capability_enabled":
                    raise
                # Observing an existing process never creates authority. Keep
                # watching without replacing it when later supervised use
                # enables controls; strict restart admission remains separate.
                health_code = "physical_capability_enabled"
            except ssl.SSLError:
                raise
            except (ConnectionError, TimeoutError, http.client.HTTPException):
                health_code = "endpoint_temporarily_unavailable"
            if ops.identity(listeners[0]) != identity or ops.listeners() != listeners:
                reject("process_identity_changed")
            if health_code:
                self.stable_since = None
                self.last_identity = identity
                return {"state": "observing_existing_runtime", "code": health_code,
                        "start_attempts": self.attempts, "adopted": self.child is None}
            if self.last_identity != identity:
                self.stable_since = now
            self.last_identity = identity
            if self.stable_since is None:
                self.stable_since = now
            if now - self.stable_since >= d["stable_seconds"]:
                self.attempts = 0
            self.missing_since = None
            return {"state": "observing", "start_attempts": self.attempts, "adopted": self.child is None}
        self.last_identity = None
        self.stable_since = None
        if ops.pending_server() or self.child is not None:
            if self.missing_since is None:
                self.missing_since = now
            if now - self.missing_since >= d["start_grace_seconds"]:
                reject("server_start_not_ready")
            return {"state": "waiting_for_existing_server", "start_attempts": self.attempts}
        self.missing_since = None
        try:
            self.policy.admission(wall)
        except LifecycleError as error:
            if str(error) not in ("pending_work", "owner_authority_active", "original_job_changed"):
                raise
            return {"state": "restart_deferred", "code": str(error), "start_attempts": self.attempts}
        if not d["allow_start"]:
            return {"state": "server_absent_observation_only", "start_attempts": self.attempts}
        if self.attempts >= d["max_start_attempts"]:
            reject("start_attempt_limit")
        if now < self.next_attempt:
            return {"state": "backoff", "start_attempts": self.attempts}
        # Recheck immediately before starting. The server's socket bind remains
        # the final arbiter; unrelated manual launches must not race deployment.
        self.policy.verify()  # Always fully verify before an actual (re)launch.
        self.policy.admission(wall)
        if ops.listeners() or ops.pending_server():
            reject("runtime_changed_before_start")
        self.attempts += 1
        try:
            self.child = ops.launch()
            self.child_started = now
        except OSError:
            self.next_attempt = now + min(60, d["backoff_seconds"] * 2 ** (self.attempts - 1))
            return {"state": "start_failed", "start_attempts": self.attempts}
        return {"state": "starting", "start_attempts": self.attempts}


def main():
    parser = argparse.ArgumentParser(description="Observe an exact qualified controller; sealed opt-in restart only.")
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--once", action="store_true")
    args = parser.parse_args()
    guardian = None
    lock_fd = None
    try:
        policy = Policy(args.manifest)
        # All manifests for the same state must contend on the same lock.
        lock_path = policy.state / "lifecycle.lock"
        lock_fd = os.open(lock_path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        info = os.fstat(lock_fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600:
            reject("unsafe_lock")
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            reject("guardian_already_running")
        guardian = Guardian(policy, MacOperations(policy))
        def stop(_signal, _frame):
            guardian.stop()
        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGINT, stop)
        previous = None
        while not guardian.stopped:
            result = guardian.step(time.monotonic(), time.time())
            if result != previous:
                print(json.dumps({"observed_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                                  **result}, sort_keys=True), flush=True)
                previous = result
            if args.once:
                if result["state"] == "observation_deferred":
                    return 3
                break
            # Interruptible small waits keep stop responsive without a worker.
            until = time.monotonic() + policy.data["poll_seconds"]
            while not guardian.stopped and time.monotonic() < until:
                if policy._verified_at is not None and time.monotonic() - policy._verified_at >= 50:
                    policy._verify_if_due()
                time.sleep(min(0.25, max(0, until - time.monotonic())))
        return 0
    except LifecycleError as error:
        print(json.dumps({"state": "blocked", "code": str(error)}), flush=True)
        return 2
    except (OSError, ValueError, TypeError, KeyError, sqlite3.Error, ssl.SSLError, http.client.HTTPException):
        print(json.dumps({"state": "blocked", "code": "runtime_verification_failed"}), flush=True)
        return 2
    finally:
        if guardian:
            guardian.stop()
        if lock_fd is not None:
            os.close(lock_fd)


if __name__ == "__main__":
    raise SystemExit(main())
