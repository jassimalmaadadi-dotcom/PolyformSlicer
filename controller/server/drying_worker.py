"""Disabled-by-default transport for one Studio drying-dialog conversation.

Startup owns the WorkerProcess and private qualification path. This is not an
HTTP command adapter. It exposes only preparation plus read-only inspection;
there is no final Start/Stop/Unload, retry, background loop or application launch.
The returned observations are UI evidence, never physical drying confirmation.
"""
from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
import math
import os
import selectors
import stat
import subprocess
import time
import uuid

from .service import ControllerError, parse_json
from .supervisor import MAX_REQUEST, MAX_STDOUT, MAX_STDERR, SupervisorError, WorkerProcess, _exact_path

MAX_CONVERSATION_SECONDS = 30.0
STUDIO_BUNDLE = "com.bambulab.bambu-studio"
STUDIO_VERSION = "02.08.02.61"


def _reject(code="invalid_drying_worker_request"):
    raise SupervisorError(code)


def _uuid(value):
    if not isinstance(value, str) or len(value) != 36:
        _reject()
    try:
        parsed = uuid.UUID(value)
    except (ValueError, AttributeError):
        _reject()
    if str(parsed) != value.lower():
        _reject()
    return value


def _text(value, maximum=256):
    try:
        valid = isinstance(value, str) and value.strip() and len(value.encode()) <= maximum and not any(ord(c) < 32 or ord(c) == 127 for c in value)
    except UnicodeError:
        valid = False
    if not valid:
        _reject()


def _integer(value, low=0, high=(1 << 64) - 1):
    if type(value) is not int or not low <= value <= high:
        _reject()


def _finite(value):
    try:
        return type(value) in (int, float) and math.isfinite(value)
    except OverflowError:
        return False


def _date(value, age):
    try:
        if not isinstance(value, str) or len(value) > 40:
            _reject()
        date = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if date.utcoffset() is None or not 0 <= (datetime.now(timezone.utc) - date).total_seconds() <= age:
            _reject()
    except (ValueError, TypeError, OverflowError):
        _reject()


def _keys(value, keys):
    if not isinstance(value, dict) or set(value) != set(keys.split()):
        _reject()


def _parameters(value, qualification):
    """Narrow mirror of DryingPreparationIntent; genuine worker revalidates it."""
    _keys(value, "review_id review_generation catalog_generation observed_at binding recipe")
    _uuid(value["review_id"])
    for key in ("review_generation", "catalog_generation"):
        _integer(value[key])
    _date(value["observed_at"], 30)
    binding, recipe = value["binding"], value["recipe"]
    _keys(binding, "printer_id serial_sha256 controller_session_id connection_id selection_generation unit_generation unit origin")
    _text(binding["printer_id"])
    for key in ("controller_session_id", "connection_id"):
        _uuid(binding[key])
    for key in ("selection_generation", "unit_generation"):
        _integer(binding[key])
    serial = binding["serial_sha256"]
    if not isinstance(serial, str) or len(serial) != 64 or any(c not in "0123456789abcdef" for c in serial):
        _reject()
    unit, origin = binding["unit"], binding["origin"]
    _keys(unit, "kind unit_id")
    _integer(unit["kind"], 3, 4); _integer(unit["unit_id"])
    if not (0 <= unit["unit_id"] <= 3 if unit["kind"] == 3 else 128 <= unit["unit_id"] <= 152):
        _reject()
    _keys(origin, "bundle_id app_version process_id process_started_at window_id layout_id")
    _integer(origin["process_id"], 1, (1 << 31) - 1)
    _integer(origin["window_id"], 1, (1 << 32) - 1)
    start = origin["process_started_at"]
    if not _finite(start) or start <= 0:
        _reject()
    _uuid(origin["layout_id"])
    if origin["bundle_id"] != STUDIO_BUNDLE or origin["app_version"] != STUDIO_VERSION:
        _reject()
    _keys(recipe, "preset_id filament_type temperature_c duration_hours rotate_spools")
    _text(recipe["preset_id"]); _text(recipe["filament_type"])
    _integer(recipe["temperature_c"], 45, 65 if unit["kind"] == 3 else 85)
    _integer(recipe["duration_hours"], 1, 24)
    if type(recipe["rotate_spools"]) is not bool:
        _reject()
    if (binding["printer_id"] != qualification["printerID"] or serial != qualification["serialSHA256"] or
            origin["layout_id"] != qualification["qualificationID"] or value["catalog_generation"] != qualification["catalogGeneration"]):
        _reject("drying_qualification_binding_changed")


def _response(raw, request_id):
    try:
        value = parse_json(raw)
    except ControllerError:
        _reject("invalid_worker_response")
    if (set(value) - {"version", "requestId", "ok", "state", "result", "error"} or
            type(value.get("version")) is not int or value["version"] != 1 or
            value.get("requestId") != request_id or type(value.get("ok")) is not bool or
            value.get("state") not in {"succeeded", "failed", "uncertain"}):
        _reject("uncorrelated_worker_response")
    if value["ok"]:
        valid = value["state"] == "succeeded" and isinstance(value.get("result"), dict) and value.get("error") is None
    elif value["state"] == "uncertain":
        valid = isinstance(value.get("result"), dict) and value.get("error") is None
    else:
        valid = value["state"] == "failed" and isinstance(value.get("error"), str) and len(value["error"]) <= 128
    if not valid:
        _reject("invalid_worker_response")
    return value


def _prepared(response, parameters, qualification_id, lease_id, previous=None):
    """Validate the success that permits the sole second, read-only request."""
    result = response["result"]
    if (set(result) != {"dryingPreparationConfigured", "evidence", "dryingPreparation", "mutationsEnabled"} or
            result.get("dryingPreparationConfigured") is not True or result.get("mutationsEnabled") is not False or
            result.get("evidence") != "drying_ui_preparation"):
        _reject("invalid_drying_worker_response")
    observation = result["dryingPreparation"]
    required = {"leaseID", "reviewID", "qualificationID", "scene", "uiInputAttempts", "physicalInputAttempted", "outcome",
                "bindingEvidence", "finalDispatchReadbackQualified"}
    if (not isinstance(observation, dict) or set(observation) != required or
            observation["leaseID"] != lease_id or observation["reviewID"] != parameters["review_id"] or
            observation["qualificationID"] != qualification_id or observation["physicalInputAttempted"] is not False or
            type(observation["uiInputAttempts"]) is not int or not 0 <= observation["uiInputAttempts"] <= 6 or
            (previous is not None and observation["uiInputAttempts"] != 0) or
            observation["outcome"] not in {"prepared_observed", "prepared_ui_only"} or
            observation["bindingEvidence"] != "qualified_physical_unit_control_and_catalog" or
            type(observation["finalDispatchReadbackQualified"]) is not bool):
        _reject("invalid_drying_worker_response")
    scene = observation["scene"]
    keys = {"origin", "dialogWindowID", "dialogFrame", "page", "recipe", "navigationEnabled", "finalStartEnabled",
            "blockedReasons", "snapshotID", "observedAt", "recipeReadback"}
    if (not isinstance(scene, dict) or not keys <= set(scene) or
            set(scene) - keys - {"materialLastObservedAt", "guideDigest"} or
            scene["origin"] != parameters["binding"]["origin"] or scene["recipe"] != parameters["recipe"] or
            scene["page"] != "guide" or scene["blockedReasons"] != [] or scene["finalStartEnabled"] is not True or
            type(scene["navigationEnabled"]) is not bool or type(scene["dialogWindowID"]) is not int or
            not 1 <= scene["dialogWindowID"] < (1 << 32)):
        _reject("invalid_drying_worker_response")
    try:
        _uuid(scene["snapshotID"]); _date(scene["observedAt"], 15)
    except SupervisorError:
        _reject("invalid_drying_worker_response")
    frame = scene["dialogFrame"]
    if (not isinstance(frame, list) or len(frame) != 2 or any(not isinstance(pair, list) or len(pair) != 2 for pair in frame) or
            any(not _finite(n) for pair in frame for n in pair) or frame[1] != [700, 500]):
        _reject("invalid_drying_worker_response")
    current = scene["recipeReadback"] == "current_fields"
    if (scene["recipeReadback"] not in {"current_fields", "settings_before_guide"} or
            observation["finalDispatchReadbackQualified"] != current or
            observation["outcome"] != ("prepared_observed" if current else "prepared_ui_only")):
        _reject("invalid_drying_worker_response")
    if previous is not None and any(scene[key] != previous[key] for key in ("origin", "dialogWindowID", "dialogFrame")):
        _reject("drying_dialog_changed")
    return scene


class DryingWorkerConversation:
    def __init__(self, process: WorkerProcess, *, enabled=False, qualification_path=None):
        if type(enabled) is not bool or not isinstance(process, WorkerProcess) or process.adapter != "studio":
            _reject("invalid_drying_worker_configuration")
        if enabled != (qualification_path is not None):
            _reject("invalid_drying_worker_configuration")
        self.process, self.enabled = process, enabled
        self.qualification_path = qualification_path
        self._qualification = None
        self._qualification_hash = None
        if enabled:
            self.qualification_path, raw = self._read_qualification()
            self._qualification_hash = hashlib.sha256(raw).digest()
            try:
                q = parse_json(raw)
                _uuid(q.get("qualificationID")); _text(q.get("printerID")); _text(q.get("expectedPrinterLabel"), 128)
                _integer(q.get("catalogGeneration"))
                if q.get("schemaVersion") != 1 or type(q.get("schemaVersion")) is not int or q.get("approvedForPreparation") is not True or q.get("applicationVersion") != STUDIO_VERSION:
                    _reject()
                serial = q.get("serialSHA256")
                if not isinstance(serial, str) or len(serial) != 64 or any(c not in "0123456789abcdef" for c in serial):
                    _reject()
            except (ControllerError, SupervisorError):
                _reject("invalid_drying_qualification")
            # Worker, not this transport, validates the complete pixel/AX layout.
            self._qualification = q

    def _read_qualification(self):
        try:
            path = _exact_path(self.qualification_path)
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
            with os.fdopen(fd, "rb") as source:
                before = os.fstat(source.fileno())
                if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or
                        stat.S_IMODE(before.st_mode) != 0o600 or before.st_nlink != 1 or not 1 <= before.st_size <= 65536):
                    _reject("private_drying_qualification_required")
                raw = source.read(65537)
                after = os.fstat(source.fileno())
                if (before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns) or len(raw) != before.st_size:
                    _reject("drying_qualification_changed")
                return path, raw
        except (OSError, RuntimeError, TypeError):
            _reject("invalid_drying_qualification_path")

    def prepare_and_inspect(self, parameters, *, expected_printer_label, request_id=None, inspection_id=None, cancel=None):
        """One explicit attempt, returning (prepare, inspect-or-None) unchanged.

        Failure/uncertainty stops after preparation. Transport errors can follow
        UI preparation, so callers must not automatically retry any exception.
        """
        if not self.enabled or self.process.adapter != "studio":
            _reject("drying_preparation_not_configured")
        if cancel is not None and cancel.is_set():
            _reject("worker_cancelled")
        _text(expected_printer_label, 128)
        if expected_printer_label != self._qualification["expectedPrinterLabel"]:
            _reject("drying_qualification_binding_changed")
        first_id = _uuid(str(uuid.uuid4()) if request_id is None else request_id)
        second_id = _uuid(str(uuid.uuid4()) if inspection_id is None else inspection_id)
        if first_id.lower() == second_id.lower():
            _reject()
        try:
            # Freeze input before any await/subprocess work; caller mutations
            # cannot retarget the inspection after preparation.
            frozen = json.loads(json.dumps(parameters, allow_nan=False))
        except (TypeError, ValueError, RecursionError):
            _reject()
        _parameters(frozen, self._qualification)
        requests = []
        for command, identifier, fields in (("prepareDryingDialog", first_id, frozen),
                                           ("inspectPreparedDryingDialog", second_id, {**frozen, "lease_id": first_id})):
            raw = json.dumps({"version": 1, "requestId": identifier, "command": command,
                              "expectedPrinterLabel": expected_printer_label, "parameters": fields},
                             allow_nan=False, separators=(",", ":")).encode() + b"\n"
            if len(raw) > MAX_REQUEST:
                _reject("worker_request_limit")
            requests.append(raw)
        worker = self.process
        if not worker.lock.acquire(blocking=False):
            _reject("worker_busy")
        process, selector = None, None
        deadline = time.monotonic() + min(MAX_CONVERSATION_SECONDS, worker.timeout)
        try:
            selector = selectors.DefaultSelector()
            worker.verify_executable()
            _, qualification = self._read_qualification()
            if hashlib.sha256(qualification).digest() != self._qualification_hash:
                _reject("drying_qualification_changed")
            if cancel is not None and cancel.is_set():
                _reject("worker_cancelled")
            if time.monotonic() >= deadline:
                _reject("worker_timeout")
            environment = {key: os.environ[key] for key in ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if key in os.environ}
            environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
            process = subprocess.Popen([str(worker.executable), "--application-path", str(worker.application),
                "--drying-preparation", "true", "--drying-qualification-path", str(self.qualification_path)],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, shell=False,
                start_new_session=True, close_fds=True, env=environment)
            for stream, event, name in ((process.stdin, selectors.EVENT_WRITE, "input"),
                                        (process.stdout, selectors.EVENT_READ, "output"), (process.stderr, selectors.EVENT_READ, "error")):
                os.set_blocking(stream.fileno(), False); selector.register(stream, event, name)
            outgoing, offset, sent, received = requests[0], 0, 0, []
            buffer, output_count, error_count, scene = bytearray(), 0, 0, None
            def close_input():
                if not process.stdin.closed:
                    if process.stdin in selector.get_map():
                        selector.unregister(process.stdin)
                    process.stdin.close()
            while selector.get_map() or process.poll() is None:
                if cancel is not None and cancel.is_set():
                    _reject("worker_cancelled")
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    _reject("worker_timeout")
                for key, _ in selector.select(min(remaining, 0.05)):
                    stream, name = key.fileobj, key.data
                    if name == "input":
                        try:
                            offset += os.write(stream.fileno(), outgoing[offset:])
                        except BlockingIOError:
                            continue
                        if offset == len(outgoing):
                            sent += 1; selector.unregister(stream)
                        continue
                    try:
                        chunk = os.read(stream.fileno(), 8192)
                    except BlockingIOError:
                        continue
                    if not chunk:
                        selector.unregister(stream); stream.close()
                        continue
                    if name == "error":
                        error_count += len(chunk)  # Never retain or log stderr content.
                        if error_count > MAX_STDERR:
                            _reject("worker_output_limit")
                        continue
                    output_count += len(chunk); buffer.extend(chunk)
                    if output_count > MAX_STDOUT:
                        _reject("worker_output_limit")
                    if len(received) >= sent:
                        _reject("invalid_worker_response")
                    if b"\n" not in buffer:
                        continue
                    line, _, extra = buffer.partition(b"\n")
                    if extra or not line:
                        _reject("invalid_worker_response")
                    buffer.clear()
                    response = _response(bytes(line), (first_id, second_id)[len(received)])
                    received.append(response)
                    if response["ok"]:
                        scene = _prepared(response, frozen, self._qualification["qualificationID"], first_id, scene)
                    if len(received) == 1 and response["ok"]:
                        outgoing, offset = requests[1], 0
                        selector.register(process.stdin, selectors.EVENT_WRITE, "input")
                    else:
                        close_input()
            if process.returncode != 0:
                _reject("worker_process_failed")
            if buffer or not received or len(received) != sent:
                _reject("invalid_worker_response")
            return received[0], received[1] if len(received) == 2 else None
        except OSError:
            _reject("worker_io_failed")
        finally:
            if selector is not None:
                selector.close()
            if process is not None:
                worker._stop(process)
                for stream in (process.stdin, process.stdout, process.stderr):
                    if stream and not stream.closed:
                        stream.close()
            worker.lock.release()
