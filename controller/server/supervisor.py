"""Explicit, bounded subprocess adapter for the genuine Studio AX worker.

Importing this module launches nothing. No action is qualified by default.
"""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import selectors
import signal
import stat
import sys
import subprocess
import threading
import time
import uuid
from functools import wraps

from .service import ControllerError, EVIDENCE, KINDS, PREPARATION_EVIDENCE, parse_json, timestamp, utc
from . import print_review, print_dispatch, dispatch_authorization
from .storage import DEFAULT_STORAGE_BUDGET, DEFAULT_FREE_SPACE_RESERVE, StorageError, validate_limits

DIAGNOSTICS = {"capabilities", "permissions", "inventory", "inspectDryingDialog", "inspectDevice", "inspectCameraSource", "inspectConnectAbout", "inspectConnectSelectedDevice"}
LAMP_COMMANDS = {"inspectChamberLight", "setChamberLight"}
LAMP_CONTROL_TIMEOUT = 15
BACKGROUND_LAMP_TIMEOUT = 2
CONNECT_ID = "com.bambulab.bambu-connect"
CONNECT_VERSION = "2.5.0-beta.15"
CONNECT_COMMANDS = {"capabilities", "inspectConnectAbout", "inspectConnectSelectedDevice", "initializeConnectAbout", "stagePackage", "inspectStage", "restoreConnectStage", "prepareConnectReview", "sendConnectReview", "recoverConnectSelectedDevice"}
STARTUP_COMMANDS = {"initializeConnectAbout"}
RECOVERY_COMMANDS = {"recoverConnectSelectedDevice", "restoreConnectStage"}
STAGING_COMMANDS = {"stagePackage", "inspectStage"}
REVIEW_COMMANDS = {"prepareConnectReview", "sendConnectReview"}
CONNECT_REVIEW_TIMEOUT = 30.0
CONNECT_GUARDED_SEND_TIMEOUT = 30.0
CONNECT_REVIEW_LOCK_WAIT = 5.0
MAX_REQUEST = 16_384
MAX_STDOUT = 65_536
MAX_STDERR = 16_384
PREACTION_ERRORS = {"invalidRequest", "unsupportedCommand", "unverifiedAction"}
STAGE_PREACTION_ERRORS = PREACTION_ERRORS | {"stagingNotConfigured", "invalidArtifactIntent", "artifactOutsideRoot",
    "unsafeArtifactLocation", "artifactMismatch", "stageStorageFailure", "storageBudgetExceeded", "insufficientStorageSpace",
    "storageBudgetBusy", "applicationNotRunning", "ambiguousApplication",
    "applicationSignatureInvalid", "accessibilityPermissionRequired", "modalWindowPresent", "unexpectedWindowCount",
    "mainWindowListUnavailable", "mainWindowAttributeUnavailable", "windowGeometryUnavailable"}

# Internal failed-review tracing: exact vocabulary, no raw request/response data.
REVIEW_TRACE_LAYERS = {"lock", "admission", "helper_request", "helper_envelope", "context_decode", "final_binding", "publication"}
REVIEW_TRACE_CODES = {
    "print_review_worker_busy", "print_review_cancelled", "print_review_observation_unqualified", "invalid_print_review",
    "invalid_json", "body_too_large", "invalid_identifier", "invalid_parameters", "stale_controller_session",
    "supervised_print_check_unavailable", "supervised_client_unenrolled", "stale_printer_selection", "prepared_stage_changed",
    "prepared_stage_unresolved", "prepared_stage_unqualified", "artifact_binding_mismatch", "print_review_not_found",
    "print_review_digest_mismatch", "print_review_integrity", "print_review_expired", "print_review_consumed",
    "prepared_review_origin_unavailable", "approved_print_review_changed", "invalid_print_review_context",
    "worker_busy", "worker_timeout", "worker_cancelled", "worker_process_failed", "worker_output_limit",
    "worker_io_failed", "invalid_worker_response", "uncorrelated_worker_response", "worker_request_limit",
    "invalid_worker_request", "unsupported_worker_command", "worker_executable_unqualified",
    "connect_review_unqualified", "connect_metadata_unqualified", "connect_observation_stale",
    "connect_identity_unqualified", "connect_review_binding_unqualified", "connect_review_project_unqualified"}
REVIEW_TRACE_NAVIGATION = {
    "retainedStage", "focusOwnedLoadedSession", "devicesNavbar", "uniqueConfiguredDeviceRoute", "configuredDeviceCardInput",
    "deviceMoreControl", "publicAboutMenuItemSearch", "publicAboutMenuItemPress", "exactSerialAboutIdentity",
    "aboutCloseAndRetainedPrintPage", "normalPrintReviewInput", "publicReviewScene", "publicReviewTarget",
    "publicSelectedMappingCard", "selectedMappingPopupInput", "stableSelectedMappingRead", "selectedMappingPopupClose",
    "stablePrintOptionsRead", "finalContinuousReviewAndRetainedArtifact"}
REVIEW_TRACE_FAILURES = {
    "invalidRequest", "unsupportedCommand", "unverifiedAction", "accessibilityPermissionRequired", "applicationNotRunning",
    "ambiguousApplication", "applicationSignatureInvalid", "accessibilityReadFailed", "inventoryTimedOut",
    "screenCapturePermissionRequired", "dialogNotRecognized", "dialogWindowNotFound", "eventPostingPermissionRequired",
    "dialogChangedDuringInspection", "screenshotFailed", "recognitionFailed", "deviceSceneNotRecognized", "targetNotVerified",
    "unsupportedApplicationVersion", "mainWindowListUnavailable", "unexpectedWindowCount", "mainWindowAttributeUnavailable",
    "modalWindowPresent", "windowGeometryUnavailable", "mainWindowCaptureNotUnique", "unqualifiedWindowAspect",
    "stagingNotConfigured", "invalidArtifactIntent", "artifactOutsideRoot", "unsafeArtifactLocation", "artifactMismatch",
    "duplicateStageAttempt", "duplicateReviewOpenAttempt", "stageStorageFailure", "openRequestFailed", "openedApplicationMismatch",
    "storageBudgetExceeded", "insufficientStorageSpace", "storageBudgetBusy", "stagedInstanceNotFound", "ambiguousStagedInstance",
    "stagedInstanceChanged", "unsafeStageLease", "unsafeOwnedSession", "stageProcessStartUnavailable",
    "stageProcessExecutableMismatch", "stageProcessSignatureInvalid", "reviewNavigationUnqualified",
    "connectInspectionUnqualified", "connectInspectionFailed"}
REVIEW_TRACE_SCOPES = {"aboutMenuStencil", "aboutMenuPressReadiness", "bundleMetadataSnapshot", "preImportBlockingStructure"}
REVIEW_TRACE_CHECKS = {"childPIDOrFrame", "unexpectedChildDescendants", "runtimeOrGeometry", "exactPublicContent", "AXPressResult", "actionReadiness"}
REVIEW_TRACE_BOOLEANS = {"navigationClaimRecorded", "documentOpenDelivered", "sendImplemented", "physicalCapabilities",
    "runtimeIdentityMatches", "elementPIDMatches", "roleMatches", "frameUnchanged", "insideMainWindow", "enabled",
    "pressAvailable", "candidateHasExactAboutText", "childPIDMatches", "childIsStaticText", "childIsImage"}


def _review_trace_token(value, vocabulary):
    return value if isinstance(value, str) and len(value) <= 80 and re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*", value) and value in vocabulary else None


def _review_trace_facts(response):
    if not isinstance(response, dict): return {}
    facts = response.get("result")
    if not isinstance(facts, dict): facts = {}
    result = {}
    for key, vocabulary in (("navigationStage", REVIEW_TRACE_NAVIGATION), ("failureCode", REVIEW_TRACE_FAILURES),
                            ("scope", REVIEW_TRACE_SCOPES), ("failedCheck", REVIEW_TRACE_CHECKS)):
        value = _review_trace_token(facts.get(key), vocabulary)
        if value is not None: result[key] = value
    for key in REVIEW_TRACE_BOOLEANS:
        if type(facts.get(key)) is bool: result[key] = facts[key]
    if "enabled" in facts and facts["enabled"] is None: result["enabled"] = None
    for key in ("sequenceElapsedSeconds", "observationElapsedSeconds"):
        value = facts.get(key)
        if type(value) in (int, float) and 0 <= value <= 120 and math.isfinite(value): result[key] = round(value, 6)
    count = facts.get("childCount")
    if type(count) is int and 0 <= count <= 16: result["childCount"] = count
    error = _review_trace_token(response.get("error"), REVIEW_TRACE_FAILURES)
    if error is not None: result["envelopeFailureCode"] = error
    return result


# A failed one-shot initializer must retain its first causal leaf without
# retaining raw accessibility, account, serial, process or request content.
STARTUP_TRACE_STAGES = {
    "initialKnownScene", "publicReviewCancel", "startupKnownDevicePage", "actualLoadedStageResolution",
    "startupDevicesNavbar", "startupConfiguredDevice", "startupAboutMenu", "startupExactSerial"}


def _startup_trace_facts(response):
    if not isinstance(response, dict) or response.get("ok") is not False: return {}
    facts = response.get("result")
    if not isinstance(facts, dict) or facts.get("scope") != "connectStartupInitialization": return {}
    result = {}
    error = _review_trace_token(response.get("error"), REVIEW_TRACE_FAILURES)
    if error is not None: result["envelopeFailureCode"] = error
    for key, vocabulary in (("failureStage", STARTUP_TRACE_STAGES),
                            ("failureCode", REVIEW_TRACE_FAILURES | {"startupStateUnqualified"})):
        value = _review_trace_token(facts.get(key), vocabulary)
        if value is not None: result[key] = value
    leaf_pairs = {
        "aboutMenuStencil": {"childPIDOrFrame", "unexpectedChildDescendants"},
        "aboutMenuPressReadiness": {"runtimeOrGeometry", "exactPublicContent", "AXPressResult", "actionReadiness"}}
    scope = _review_trace_token(facts.get("failureDiagnosticScope"), leaf_pairs)
    check = _review_trace_token(facts.get("failureDiagnosticCheck"), leaf_pairs.get(scope, set()))
    if scope is not None and check is not None:
        result["failureDiagnosticScope"] = scope
        result["failureDiagnosticCheck"] = check
    claimed = facts.get("startupNavigationClaimRecorded")
    if type(claimed) is bool: result["startupNavigationClaimRecorded"] = claimed
    return result


def _record_startup_failure(response):
    facts = _startup_trace_facts(response)
    if facts:
        try:
            print(json.dumps({"event": "connect_startup_failed", **facts}, sort_keys=True, separators=(",", ":")),
                  file=sys.stderr, flush=True)
        except (OSError, ValueError):
            # Diagnostics cannot change startup admission or hide its result.
            pass
    return facts


def _record_preparation_failure(command, response=None, error=None):
    """Keep the first causal category without raw AX text, paths or identity."""
    if command not in {"stagePackage", "inspectStage", "restoreConnectStage", "capabilities"}:
        return
    vocabulary = REVIEW_TRACE_FAILURES | STAGE_PREACTION_ERRORS | {
        "stagedInstanceChanged", "connectImportContinuationUnqualified", "openedApplicationMismatch",
        "connectInspectionFailed", "worker_timeout", "worker_cancelled", "worker_process_failed",
        "worker_io_failed", "worker_output_limit", "invalid_worker_response", "stage_restoration_unqualified"}
    result = {"event": "connect_preparation_failed", "command": command}
    if isinstance(response, dict):
        code = _review_trace_token(response.get("error"), vocabulary)
        if code is not None: result["failureCode"] = code
        payload = response.get("result")
        if isinstance(payload, dict):
            code = _review_trace_token(payload.get("failureCode"), vocabulary)
            if code is not None: result["continuationFailureCode"] = code
            for key in ("importInvoked", "fileImportConfirmationClaimRecorded"):
                if type(payload.get(key)) is bool: result[key] = payload[key]
    code = _review_trace_token(str(error), vocabulary) if error is not None else None
    if code is not None: result["transportFailureCode"] = code
    try:
        print(json.dumps(result, sort_keys=True, separators=(",", ":")), file=sys.stderr, flush=True)
    except (OSError, ValueError):
        pass


class SupervisorError(Exception):
    """Only fixed public error categories escape the subprocess boundary."""


class _ObservationCancellation:
    """User review may interrupt optional observation, never a command."""
    def __init__(self, shutdown, waiting):
        self.shutdown, self.waiting = shutdown, waiting

    def is_set(self):
        return self.waiting.is_set() or (self.shutdown is not None and self.shutdown.is_set())


def _serialized_operation(method):
    @wraps(method)
    def call(self, *args, **kwargs):
        with self.operation_lock:
            return method(self, *args, **kwargs)
    return call


def _exact_path(value, directory=False):
    path = Path(value)
    if not path.is_absolute() or path.resolve(strict=True) != path:
        raise SupervisorError("noncanonical_worker_path")
    info = path.lstat()
    if (directory and not stat.S_ISDIR(info.st_mode)) or (not directory and not stat.S_ISREG(info.st_mode)):
        raise SupervisorError("invalid_worker_path")
    return path


class WorkerProcess:
    def __init__(self, executable, application, executable_sha256, *, timeout=15, artifact_root=None, stage_root=None,
                 storage_budget_bytes=DEFAULT_STORAGE_BUDGET, free_space_reserve_bytes=DEFAULT_FREE_SPACE_RESERVE,
                 adapter="studio", supervised_send=False, lamp_control=False,
                 motion_control=False, motion_qualification_path=None, motion_state_root=None,
                 motion_qualification_sha256=None, motion_printer_serial=None):
        try:
            self.executable = _exact_path(executable)
            self.application = _exact_path(application, directory=True)
        except (OSError, RuntimeError):
            raise SupervisorError("invalid_worker_path") from None
        if self.application.suffix != ".app" or not 0.05 <= timeout <= 60 or adapter not in ("studio", "connect"):
            raise SupervisorError("invalid_worker_configuration")
        if type(supervised_send) is not bool or (supervised_send and (adapter != "connect" or artifact_root is None or stage_root is None)):
            raise SupervisorError("invalid_worker_configuration")
        self.supervised_send = supervised_send
        if type(lamp_control) is not bool or (lamp_control and adapter != "studio"):
            raise SupervisorError("invalid_worker_configuration")
        self.lamp_control = lamp_control
        self.motion_control = motion_control
        if (type(motion_control) is not bool or
                (motion_control and (adapter != "studio" or motion_qualification_path is None or motion_state_root is None or
                    type(motion_qualification_sha256) is not str or re.fullmatch(r"[a-f0-9]{64}", motion_qualification_sha256) is None or
                    type(motion_printer_serial) is not str or re.fullmatch(r"[A-Z0-9]{10,32}", motion_printer_serial) is None)) or
                (not motion_control and any(v is not None for v in (motion_qualification_path, motion_state_root,
                                                                  motion_qualification_sha256, motion_printer_serial)))):
            raise SupervisorError("invalid_worker_configuration")
        self.adapter = adapter
        self.motion_qualification_path = motion_qualification_path
        self.motion_qualification_sha256 = motion_qualification_sha256
        self.motion_printer_serial = motion_printer_serial
        self.adapter_arguments = ["--adapter", "connect"] if adapter == "connect" else []
        if supervised_send: self.adapter_arguments.extend(["--supervised-send", "true"])
        if lamp_control: self.adapter_arguments.extend(["--lamp-control", "true"])
        if motion_control:
            try:
                qualification = _exact_path(motion_qualification_path)
                state_root = _exact_path(motion_state_root, directory=True)
                q, directory = qualification.stat(), state_root.stat()
                if (q.st_uid != os.geteuid() or stat.S_IMODE(q.st_mode) != 0o600 or q.st_nlink != 1 or
                        not 1 <= q.st_size <= 65536 or directory.st_uid != os.geteuid() or
                        stat.S_IMODE(directory.st_mode) != 0o700):
                    raise SupervisorError("private_motion_configuration_required")
                self.adapter_arguments.extend(["--motion-control", "true", "--motion-qualification-path", str(qualification),
                    "--motion-state-root", str(state_root), "--motion-qualification-sha256", motion_qualification_sha256,
                    "--motion-printer-serial", motion_printer_serial])
                self.verify_motion_qualification()
            except (OSError, RuntimeError):
                raise SupervisorError("invalid_worker_path") from None
        self.expected_sha = executable_sha256
        self.stage_arguments = []
        self.stage_root = None
        if (artifact_root is None) != (stage_root is None):
            raise SupervisorError("invalid_worker_configuration")
        try:
            validate_limits(storage_budget_bytes, free_space_reserve_bytes)
        except StorageError:
            raise SupervisorError("invalid_worker_configuration") from None
        if artifact_root is not None:
            try:
                roots = []
                for flag, value in (("--artifact-root", artifact_root), ("--stage-root", stage_root)):
                    path = _exact_path(value, directory=True)
                    info = path.stat()
                    if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
                        raise SupervisorError("private_worker_directory_required")
                    roots.append(path)
                    self.stage_arguments.extend([flag, str(path)])
                if (roots[0] == roots[1] or roots[0] in roots[1].parents or roots[1] in roots[0].parents or
                        roots[0].stat().st_dev != roots[1].stat().st_dev):
                    raise SupervisorError("invalid_worker_configuration")
                self.stage_root = roots[1]
                self.stage_arguments.extend(["--storage-budget-bytes", str(storage_budget_bytes),
                                             "--free-space-reserve-bytes", str(free_space_reserve_bytes)])
            except (OSError, RuntimeError):
                raise SupervisorError("invalid_worker_path") from None
        self.timeout = timeout
        self.lock = threading.Lock()
        self.verify_executable()
        self._motion_capability_cache = None
        self._motion_capability_key = self._motion_configuration_key() if self.motion_control else None

    def _motion_configuration_key(self):
        # Configuration identity only; cached flags never describe live printer
        # readiness, permissions, selection, freshness or physical outcome.
        return json.dumps((str(self.executable), self.expected_sha, str(self.application), self.adapter,
            tuple(self.adapter_arguments), tuple(self.stage_arguments), self.timeout,
            self.motion_control, str(self.motion_qualification_path), self.motion_qualification_sha256,
            self.motion_printer_serial, self.lamp_control, self.supervised_send), allow_nan=False)

    def _verify_motion_capability_key(self):
        if (not self.motion_control or self.adapter != "studio" or
                self._motion_configuration_key() != self._motion_capability_key):
            self._motion_capability_cache = None
            raise SupervisorError("motion_capability_configuration_changed")
        self.verify_executable()
        self.verify_motion_qualification()

    def prewarm_motion_capabilities(self, *, cancel=None):
        """Explicit startup-only static query. Never called from GET/status."""
        self._motion_capability_cache = None
        try:
            self._verify_motion_capability_key()
            request_id = str(uuid.uuid4())
            response = self.request("capabilities", request_id=request_id, cancel=cancel)
            self._verify_motion_capability_key()
            value = response.get("result")
            if (type(response.get("version")) is not int or response["version"] != 1 or response.get("requestId") != request_id or
                    response.get("ok") is not True or response.get("state") != "succeeded" or
                    response.get("error") is not None or type(value) is not dict or
                    value.get("motionControlConfigured") is not True or value.get("mutationsEnabled") is not False or
                    type(value.get("supportedCommands")) is not list or not 2 <= len(value["supportedCommands"]) <= 64 or
                    any(type(c) is not str or not 1 <= len(c) <= 64 for c in value["supportedCommands"]) or
                    len(set(value["supportedCommands"])) != len(value["supportedCommands"]) or
                    not {"home", "jog"} <= set(value["supportedCommands"])):
                raise SupervisorError("motion_capabilities_unavailable")
            if cancel is not None and cancel.is_set():
                raise SupervisorError("worker_cancelled")
            self._motion_capability_cache = tuple(value["supportedCommands"])
            return True
        except Exception:
            self._motion_capability_cache = None
            raise

    def motion_capabilities(self):
        """Read the pinned static result; never launch/retry a capability query."""
        try:
            self._verify_motion_capability_key()
            if self._motion_capability_cache is None:
                raise SupervisorError("motion_capabilities_unavailable")
            return {"motionControlConfigured": True, "mutationsEnabled": False,
                    "supportedCommands": list(self._motion_capability_cache)}
        except Exception:
            self._motion_capability_cache = None
            raise

    def verify_executable(self):
        try:
            fd = os.open(self.executable, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
            with os.fdopen(fd, "rb") as source:
                before = os.fstat(source.fileno())
                if (not stat.S_ISREG(before.st_mode) or before.st_uid not in (0, os.geteuid()) or
                        before.st_mode & 0o022 or not before.st_mode & 0o111 or before.st_size > 64 << 20):
                    raise SupervisorError("invalid_worker_executable")
                digest = hashlib.sha256()
                while True:
                    data = source.read(65_536)
                    if not data:
                        break
                    digest.update(data)
                after = os.fstat(source.fileno())
                if ((before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) !=
                        (after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns) or
                        digest.hexdigest() != self.expected_sha):
                    raise SupervisorError("worker_build_changed")
        except OSError:
            raise SupervisorError("worker_executable_unavailable") from None

    @staticmethod
    def _stop(process):
        # The session belongs to this invocation. A child can retain a pipe
        # after its parent exits, so terminate that group as well.
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except PermissionError as denied:
            # Darwin can reject SIGKILL during exit. Reap the child and
            # confirm its entire group has gone before accepting that race.
            if process.poll() is None:
                raise
            try:
                os.killpg(process.pid, 0)
            except ProcessLookupError:
                return
            raise denied
        try:
            process.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass

    def verify_motion_qualification(self):
        if not self.motion_control:
            return
        # Worker independently checks the same expected SHA against the exact
        # bytes it decodes, closing the launch/path reread race.
        try:
            path = _exact_path(self.motion_qualification_path)
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
            with os.fdopen(fd, "rb") as source:
                before = os.fstat(source.fileno())
                if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or
                        stat.S_IMODE(before.st_mode) != 0o600 or before.st_nlink != 1 or not 1 <= before.st_size <= 65536):
                    raise SupervisorError("private_motion_configuration_required")
                raw = source.read(65537)
                after = os.fstat(source.fileno())
                if ((before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) !=
                        (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns) or
                        hashlib.sha256(raw).hexdigest() != self.motion_qualification_sha256):
                    raise SupervisorError("motion_qualification_changed")
        except (OSError, RuntimeError):
            raise SupervisorError("private_motion_configuration_required") from None

    def request(self, command, *, request_id=None, fields=None, cancel=None, background_observation=False):
        if type(background_observation) is not bool or (background_observation and
                (self.adapter != "studio" or command not in {"capabilities", "inspectChamberLight"})):
            raise SupervisorError("unsupported_worker_command")
        if command == "set_chamber_light":
            raise SupervisorError("unsupported_worker_command")
        if command == "sendConnectReview" and not self.supervised_send:
            raise SupervisorError("unsupported_worker_command")
        if command == "setChamberLight" and not self.lamp_control:
            raise SupervisorError("unsupported_worker_command")
        if command in {"jog", "home"} and not self.motion_control:
            raise SupervisorError("unsupported_worker_command")
        if command not in DIAGNOSTICS and command not in KINDS and command not in STAGING_COMMANDS and command not in REVIEW_COMMANDS and command not in STARTUP_COMMANDS and command not in RECOVERY_COMMANDS and command not in LAMP_COMMANDS:
            raise SupervisorError("unsupported_worker_command")
        if (self.adapter == "connect" and command not in CONNECT_COMMANDS) or (self.adapter == "studio" and command in ({"inspectConnectAbout", "inspectConnectSelectedDevice"} | REVIEW_COMMANDS | STARTUP_COMMANDS | RECOVERY_COMMANDS)):
            raise SupervisorError("unsupported_worker_command")
        try:
            request_id = str(uuid.UUID(request_id)) if request_id else str(uuid.uuid4())
        except (ValueError, TypeError, AttributeError):
            raise SupervisorError("invalid_worker_request") from None
        fields = fields or {}
        if (not isinstance(fields, dict) or any(not isinstance(key, str) for key in fields) or
                set(fields) & {"version", "requestId", "command"}):
            raise SupervisorError("invalid_worker_request")
        request = {"version": 1, "requestId": request_id, "command": command, **fields}
        try:
            raw = json.dumps(request, allow_nan=False, separators=(",", ":")).encode() + b"\n"
        except (TypeError, ValueError, RecursionError):
            raise SupervisorError("invalid_worker_request") from None
        if len(raw) > MAX_REQUEST:
            raise SupervisorError("worker_request_limit")
        if not self.lock.acquire(blocking=False):
            raise SupervisorError("worker_busy")
        process = None
        selector = selectors.DefaultSelector()
        try:
            self.verify_executable()
            self.verify_motion_qualification()
            if command in {"home", "jog"}:
                self._verify_motion_capability_key()
            # No shell, credentials, arbitrary arguments, DYLD injection or
            # automatic application launch. Worker independently verifies the
            # exact running Studio bundle/team/signature before inspecting UI.
            environment = {k: os.environ[k] for k in ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
            environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
            process = subprocess.Popen([str(self.executable), "--application-path", str(self.application), *self.adapter_arguments, *self.stage_arguments],
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                       shell=False, start_new_session=True, close_fds=True, env=environment)
            for stream, events, name in ((process.stdin, selectors.EVENT_WRITE, "input"),
                                         (process.stdout, selectors.EVENT_READ, "output"),
                                         (process.stderr, selectors.EVENT_READ, "error")):
                os.set_blocking(stream.fileno(), False)
                selector.register(stream, events, name)
            offset = 0
            output, error_count = bytearray(), 0
            # Fixed protocol budgets, never caller-supplied timeout values.
            # Legacy Send/default commands retain their configured budget.
            budget = (min(self.timeout, BACKGROUND_LAMP_TIMEOUT) if background_observation else
                      LAMP_CONTROL_TIMEOUT if command == "setChamberLight" else
                      CONNECT_REVIEW_TIMEOUT if command in {"prepareConnectReview", "initializeConnectAbout", "recoverConnectSelectedDevice"} else
                      CONNECT_GUARDED_SEND_TIMEOUT if command == "sendConnectReview" and fields.get("mode") == dispatch_authorization.MODE else
                      self.timeout)
            deadline = time.monotonic() + budget
            while selector.get_map():
                if cancel is not None and cancel.is_set():
                    raise SupervisorError("worker_cancelled")
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise SupervisorError("worker_timeout")
                for key, _ in selector.select(min(remaining, 0.05)):
                    stream, name = key.fileobj, key.data
                    if name == "input":
                        try:
                            count = os.write(stream.fileno(), raw[offset:])
                        except BrokenPipeError:
                            raise SupervisorError("worker_closed_input") from None
                        offset += count
                        if offset == len(raw):
                            selector.unregister(stream)
                            stream.close()  # exactly one request, then EOF
                    else:
                        chunk = os.read(stream.fileno(), 4096)
                        if not chunk:
                            selector.unregister(stream)
                            stream.close()
                        elif name == "output":
                            output.extend(chunk)
                            if len(output) > MAX_STDOUT:
                                raise SupervisorError("worker_output_limit")
                        else:
                            error_count += len(chunk)  # content deliberately discarded
                            if error_count > MAX_STDERR:
                                raise SupervisorError("worker_output_limit")
            while process.poll() is None:
                if cancel is not None and cancel.is_set():
                    raise SupervisorError("worker_cancelled")
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise SupervisorError("worker_timeout")
                try:
                    process.wait(timeout=min(remaining, 0.05))
                except subprocess.TimeoutExpired:
                    pass
            code = process.returncode
            if code != 0:
                raise SupervisorError("worker_process_failed")
            lines = [line for line in bytes(output).splitlines() if line.strip()]
            if len(lines) != 1:
                raise SupervisorError("invalid_worker_response")
            try:
                response = parse_json(lines[0])
            except ControllerError:
                raise SupervisorError("invalid_worker_response") from None
            if (set(response) - {"version", "requestId", "ok", "state", "result", "error"} or
                    type(response.get("version")) is not int or response["version"] != 1 or
                    response.get("requestId") != request_id or type(response.get("ok")) is not bool or
                    response.get("state") not in ("succeeded", "failed", "uncertain")):
                raise SupervisorError("uncorrelated_worker_response")
            if response["ok"]:
                if response["state"] != "succeeded" or not isinstance(response.get("result"), dict) or response.get("error") is not None:
                    raise SupervisorError("invalid_worker_response")
            elif response["state"] == "uncertain":
                if not isinstance(response.get("result"), dict) or response.get("error") is not None:
                    raise SupervisorError("invalid_worker_response")
            elif response["state"] != "failed" or not isinstance(response.get("error"), str):
                raise SupervisorError("invalid_worker_response")
            return response
        except OSError:
            raise SupervisorError("worker_io_failed") from None
        finally:
            selector.close()
            if process is not None:
                self._stop(process)
                for stream in (process.stdin, process.stdout, process.stderr):
                    if stream and not stream.closed:
                        stream.close()
            self.lock.release()


class WorkerSupervisor:
    def __init__(self, service, process, *, printer_id, printer_label, qualified_commands=(), cancel=None,
                 adapter="studio", expected_printer_serial=None, review_observation_qualified=False,
                 enrolled_app_instance_id=None, supervised_print_authorization_file=None, supervised_dispatch_authorize=False,
                 lamp_process=None, lamp_control_qualified=False, paired_print_confirmation=False, device_recovery_qualified=False):
        if any(not isinstance(v, str) or not v.strip() or len(v.encode()) > 128 or
               any(ord(c) < 32 or ord(c) == 127 for c in v) for v in (printer_id, printer_label)):
            raise SupervisorError("invalid_worker_target")
        if set(qualified_commands) - set(KINDS):
            raise SupervisorError("unqualified_worker_command")
        if adapter not in ("studio", "connect"):
            raise SupervisorError("invalid_worker_configuration")
        if adapter == "connect":
            if (not isinstance(expected_printer_serial, str) or re.fullmatch(r"[A-Z0-9]{10,32}", expected_printer_serial) is None or
                    set(qualified_commands) - {"refresh_status", "prepare_print", "print"}):
                raise SupervisorError("invalid_worker_configuration")
        elif expected_printer_serial is not None:
            raise SupervisorError("invalid_worker_configuration")
        if (type(review_observation_qualified) is not bool or
                (review_observation_qualified and (adapter != "connect" or "prepare_print" not in qualified_commands))):
            raise SupervisorError("invalid_worker_configuration")
        if adapter == "connect" and "print" in qualified_commands and ("prepare_print" not in qualified_commands or not review_observation_qualified or enrolled_app_instance_id is None or (supervised_print_authorization_file is None and not paired_print_confirmation)):
            raise SupervisorError("invalid_worker_configuration")
        if (type(supervised_dispatch_authorize) is not bool or (supervised_dispatch_authorize and
                (adapter != "connect" or "prepare_print" not in qualified_commands or not review_observation_qualified or
                 enrolled_app_instance_id is None or (supervised_print_authorization_file is None and not paired_print_confirmation)))):
            raise SupervisorError("invalid_worker_configuration")
        if enrolled_app_instance_id is not None:
            try: print_review.identifier(enrolled_app_instance_id)
            except print_review.ReviewInvalid: raise SupervisorError("invalid_worker_configuration") from None
        if supervised_print_authorization_file is not None:
            _exact_path(supervised_print_authorization_file)
        self.enrolled_app_instance_id = enrolled_app_instance_id
        self.supervised_print_authorization_file = supervised_print_authorization_file
        if type(device_recovery_qualified) is not bool or (device_recovery_qualified and adapter != "connect"):
            raise SupervisorError("invalid_worker_configuration")
        self.device_recovery_qualified = device_recovery_qualified
        self.recovery_attempts = 0
        self.next_device_recovery = 0
        self.review_observation_qualified = review_observation_qualified
        self.operation_lock = threading.RLock()
        self.review_waiter_lock = threading.Lock()
        self.review_waiters = 0
        self.review_waiting = threading.Event()
        self.observation_thread = threading.local()
        self.adapter, self.expected_printer_serial = adapter, expected_printer_serial
        self.connect_process = None
        self.connect_review_observation = None
        self.service, self.process = service, process
        self.service.print_tracking.owner_client_id = enrolled_app_instance_id
        if (type(lamp_control_qualified) is not bool or
                (lamp_process is not None and (getattr(lamp_process, "adapter", None) != "studio" or
                    getattr(lamp_process, "executable", None) != getattr(process, "executable", None) or
                    getattr(lamp_process, "expected_sha", None) != getattr(process, "expected_sha", None))) or
                (lamp_control_qualified and (lamp_process is None or getattr(lamp_process, "lamp_control", False) is not True))):
            raise SupervisorError("invalid_worker_configuration")
        self.lamp_process, self.lamp_control_qualified = lamp_process, lamp_control_qualified
        self.last_lamp_diagnostic = None
        self.next_background_lamp_observation = 0
        self.service.supervised_print_check = bool(adapter == "connect" and review_observation_qualified and enrolled_app_instance_id is not None)
        if type(paired_print_confirmation) is not bool or (paired_print_confirmation and not supervised_dispatch_authorize):
            raise SupervisorError("invalid_worker_configuration")
        self.paired_print_confirmation = paired_print_confirmation
        self.service.paired_print_confirmation = paired_print_confirmation
        self.supervised_dispatch_authorize = supervised_dispatch_authorize
        self.service.supervised_dispatch_authorize = supervised_dispatch_authorize
        self.service.guarded_dispatch_validator = self._validate_guarded_dispatch_context if supervised_dispatch_authorize else None
        self.printer_id, self.printer_label = printer_id, printer_label
        self.worker_id = "supervisor-" + str(uuid.uuid4())
        # Explicit integration policy, never learned from arbitrary worker JSON.
        self.qualified_commands = frozenset(qualified_commands) | ({"set_chamber_light"} if lamp_control_qualified else set())
        self.preparation_supported = False
        if "prepare_print" in self.qualified_commands:
            self.service.configure_preparation_reconciliation(self.worker_id, self.printer_id)
        self.cancel = cancel
        self.last_diagnostic = None
        self.last_review_diagnostic = None
        self.connect_initialization_attempted = False
        self.connect_initialization_diagnostic = None

    def _request(self, command, **arguments):
        cancellation = self.cancel
        if (getattr(self.observation_thread, "active", False) and command in {
                "capabilities", "inspectConnectAbout", "inspectConnectSelectedDevice", "recoverConnectSelectedDevice"}):
            cancellation = _ObservationCancellation(self.cancel, self.review_waiting)
        return self.process.request(command, cancel=cancellation, **arguments)

    @_serialized_operation
    def initialize_connect_session(self):
        """Single startup only, before HTTP serving. Refresh never navigates."""
        if self.connect_initialization_attempted:
            return self.connect_initialization_diagnostic
        self.connect_initialization_attempted = True
        if self.adapter != "connect" or "prepare_print" not in self.qualified_commands:
            return self.unavailable("connect_startup_not_configured")
        reason = "connect_startup_state_required"
        startup_failure = {}
        try:
            if self.cancel is not None and self.cancel.is_set():
                raise SupervisorError("connect_startup_cancelled")
            if self.service.startup_navigation_blocked():
                reason = "printer_action_unresolved"
                raise SupervisorError(reason)
            capability = self._request("capabilities")
            self.preparation_supported = (capability["ok"] and capability["result"].get("uiPreparationConfigured") is True and
                                          self._supports(capability["result"], "stagePackage") and self._supports(capability["result"], "inspectStage"))
            if not capability["ok"] or not self._supports(capability["result"], "initializeConnectAbout"):
                raise SupervisorError("connect_startup_unavailable")
            # Check again immediately before the only navigation invocation.
            if self.service.startup_navigation_blocked():
                reason = "printer_action_unresolved"
                raise SupervisorError(reason)
            if self.cancel is not None and self.cancel.is_set():
                raise SupervisorError("connect_startup_cancelled")
            observed = self._request("initializeConnectAbout", fields={"expectedPrinterSerial": self.expected_printer_serial,
                                                                       "expectedPrinterLabel": self.printer_label})
            if not observed["ok"]:
                startup_failure = _record_startup_failure(observed)
                raise SupervisorError(reason)
            self._publish_connect_identity(observed["result"], observed.get("requestId"))
            self.connect_initialization_diagnostic = {"state": "ready", "reason": "connect_device_identity_observed"}
            return self.connect_initialization_diagnostic
        except (SupervisorError, ControllerError):
            self.unavailable(reason)
            self.connect_initialization_diagnostic = {"state": "manual_state_required", "reason": reason}
            if startup_failure:
                self.connect_initialization_diagnostic["worker_failure"] = startup_failure
            return self.connect_initialization_diagnostic

    def run_task_control(self):
        # Only a separately qualified adapter may be installed by trusted setup.
        # The production Connect adapter currently has no exact task-ID proof.
        with self.operation_lock:
            if self.service.task_controls is None: return None
            return self.service.task_controls.execute_next()

    def _validate_guarded_dispatch_context(self, worker_id, process, client_id, review=None):
        """Trusted config/process check only; it never navigates or renews hardware proof."""
        if (not self.supervised_dispatch_authorize or self.adapter != "connect" or not self.review_observation_qualified or
                "prepare_print" not in self.qualified_commands or (self.supervised_print_authorization_file is None and not self.paired_print_confirmation)):
            raise ControllerError("capability_unavailable",409)
        if self.cancel is not None and self.cancel.is_set(): raise ControllerError("print_review_cancelled",409)
        if self.enrolled_app_instance_id is None or (client_id is not None and client_id != self.enrolled_app_instance_id):
            raise ControllerError("supervised_client_unenrolled",409)
        if (worker_id != self.worker_id or self.connect_process is None or not isinstance(process,(tuple,list)) or len(process) != 2 or
                type(process[0]) is not int or process[0] <= 0 or type(process[1]) not in (int,float) or
                not math.isfinite(process[1]) or process[1] <= 0 or list(process) != list(self.connect_process)):
            raise ControllerError("prepared_review_origin_unavailable",409)
        if review is not None and (review["target"]["printer_id"] != self.printer_id or review["target"]["serial"] != self.expected_printer_serial):
            raise ControllerError("stale_printer_selection",409)

    def confirm_existing_print_review(self, raw):
        if not self.paired_print_confirmation: raise ControllerError("capability_unavailable",409)
        return self.authorize_existing_print_review(raw, paired=True)

    def authorize_existing_print_review(self, raw, *, paired=False):
        """Bounded fast owner check. No helper request or hardware freshness is implied."""
        if not self.supervised_dispatch_authorize: raise ControllerError("capability_unavailable",409)
        if not self._acquire_review_lock(): raise ControllerError("print_review_worker_busy",409)
        try:
            requested = parse_json(raw)
            if set(requested) != {"schema_version","controller_id","session_id","printer_id","artifact_id","parameters",
                                  "approved_review","client_instance_id","mode"} | ({"confirmation"} if paired else set()) or requested.get("mode") != dispatch_authorization.MODE:
                raise ControllerError("invalid_print_review",400)
            confirmation = requested.pop("confirmation") if paired else None
            reference,client = requested.pop("approved_review"),requested.pop("client_instance_id")
            requested.pop("mode")
            try:
                print_dispatch.reference(reference);print_review.identifier(client)
            except print_review.ReviewInvalid: raise ControllerError("invalid_print_review",400) from None
            self._validate_guarded_dispatch_context(self.worker_id,self.connect_process,client)
            intent = print_review.canonical(requested)
            body = self.service._print_review_intent(intent)
            if body["printer_id"] != self.printer_id: raise ControllerError("stale_printer_selection",409)
            origin = self.service._prepared_review_origins.get(reference["review_id"])
            if not origin: raise ControllerError("prepared_review_origin_unavailable",409)
            with self.service.lock:
                row = self.service.db.execute("SELECT * FROM jobs WHERE id=?",(origin["stage_request_id"],)).fetchone()
                stage = self.service._job(row) if row else None
                # Validate immutable choices/enrollment before a missing owner
                # grant is turned into a useful metadata-only response.
                self.service._guarded_context(intent,reference,self.worker_id,self.connect_process,stage)
                if paired:
                    return self.service.issue_paired_print_confirmation(intent,reference,client,self.worker_id,self.connect_process,stage,confirmation)
                try: owner = print_dispatch.read_authorization(self.supervised_print_authorization_file)
                except (OSError,ValueError,TypeError,print_review.ReviewInvalid): owner = None
                self._validate_guarded_dispatch_context(self.worker_id,self.connect_process,client)
                return self.service.issue_dispatch_authorization(intent,reference,client,self.worker_id,self.connect_process,stage,owner)
        finally:
            self.operation_lock.release()

    @staticmethod
    def _supports(payload, command):
        commands = payload.get("supportedCommands")
        return (isinstance(commands, list) and len(commands) <= 32 and
                all(isinstance(value, str) for value in commands) and command in commands)

    def _publish_device(self, result, evidence):
        observation = result.get("deviceInspection")
        if (result.get("evidence") != evidence or result.get("mutationsEnabled") is not False or
                not isinstance(observation, dict) or observation.get("sceneVerified") is not True or
                observation.get("selectedPrinterVerified") is not True or
                observation.get("selectedPrinterLabel") != self.printer_label or
                observation.get("onlineVerified") is not True or
                observation.get("noConnectionErrorBannerVerified") is not True or
                observation.get("onlineEvidence") != "studioReportedWeakSignal" or
                observation.get("phaseIsSubmissionAcceptance") is not False or
                observation.get("cloudConnectionVerified") is not False or
                observation.get("idleVerified") is not False):
            raise SupervisorError("device_evidence_unqualified")
        capabilities = observation.get("capabilities")
        legacy_kinds = set(KINDS) - {"set_chamber_light"}
        device_kinds = legacy_kinds - {"prepare_print"}
        if (not isinstance(capabilities, dict) or set(capabilities) not in (device_kinds, legacy_kinds, set(KINDS), set(KINDS) - {"prepare_print"}) or
                capabilities.get("refresh_status") is not True or
                any(capabilities[k] is not False for k in capabilities if k != "refresh_status")):
            raise SupervisorError("device_evidence_unqualified")
        try:
            captured_at = observation["capturedAt"]
            if not -5 <= self.service.wall() - timestamp(captured_at) <= 30:
                raise SupervisorError("device_observation_stale")
            snapshot_id = str(uuid.UUID(observation["snapshotID"]))
        except (KeyError, ValueError, TypeError, AttributeError, ControllerError):
            raise SupervisorError("device_evidence_unqualified") from None
        # Finished is the last job panel, not proof of idle, new acceptance,
        # Cloud connectivity or when the printer last reported telemetry.
        printer = {"id": self.printer_id, "name": self.printer_label,
                   "state": "finished" if observation.get("observedJobPhase") == "finished" else "unknown",
                   "observed_at": captured_at, "cloud_connected": None}
        allowed = {k: k == "refresh_status" and k in self.qualified_commands for k in KINDS}
        allowed["prepare_print"] = "prepare_print" in self.qualified_commands and self.preparation_supported
        self.service.worker_update(self.worker_id, allowed, printer)
        self.last_diagnostic = {"category": "studio_online_ui_observed", "printer_status_published": True,
                                "observation_kind": "studio_ui_capture", "printer_report_time_verified": False,
                                "snapshot_id": snapshot_id}
        return {"observation_kind": "studio_ui_capture", "printer_report_time_verified": False,
                "observed_at": captured_at, "snapshot_id": snapshot_id}

    @_serialized_operation
    def unavailable(self, reason):
        # Keep the prior process binding only for same-ID read-only inspection
        # of a retained import attempt. This never preserves published readiness.
        self.connect_review_observation = None
        direct = self._direct_link_printer()
        self.service.worker_update(self.worker_id, {k: False for k in KINDS}, direct)
        self.last_diagnostic = {"category": reason, "printer_status_published": False}
        if direct is not None:
            self.last_diagnostic["direct_link_identity_published"] = True
        return self.last_diagnostic

    def _direct_link_printer(self):
        """The printer as the companion's own authenticated link reports it.

        Bambu Connect's window is one way to know which printer this is. The
        report stream is another, and the stronger one: a TLS session to the
        printer's own certificate, bound to the configured serial. When the
        window cannot be read (hidden, a dialog, another page), what runs over
        that link (status, files, network printing, the print controls,
        movement) no longer waits for it. Preparing a print through Bambu
        Connect still needs the window, so no capability is published here.
        Owner's decision, 11 Nov 2026.
        """
        runtime = getattr(self.service, "motion_controls", None)
        if self.adapter != "connect" or runtime is None or not isinstance(self.expected_printer_serial, str):
            return None
        try:
            subscription, _, current = runtime.model_admission_status()
            age = runtime.model_report_age()
        except Exception:
            return None
        expected = hashlib.sha256(self.expected_printer_serial.encode()).hexdigest()
        if (current is not True or type(age) not in (int, float) or not 0 <= age <= 30 or
                type(subscription) is not dict or subscription.get("printer_serial_sha256") != expected):
            return None
        return {"id": self.printer_id, "name": self.printer_label, "state": "unknown",
                "observed_at": utc(self.service.wall() - age), "cloud_connected": None,
                "identity": {"schema_version": 1, "serial_sha256": expected, "source": "lan_authenticated_mqtt"}}

    def _load_supervised_authorization(self):
        if (not self.supervised_print_authorization_file or "print" not in self.qualified_commands or
                self.connect_process is None or not self._preserve_fresh_connect_review()):
            self.service.clear_supervised_print(); return False
        try:
            auth = print_dispatch.read_authorization(self.supervised_print_authorization_file)
            self.service.configure_supervised_print(auth,self.worker_id,self.connect_process,self.enrolled_app_instance_id)
            used = self.service.db.execute("SELECT job FROM job_supervised_print WHERE readiness=?",(auth["readiness_id"],)).fetchone()
            binding = self.service._supervised_ready(self.printer_id,job_id=used["job"] if used else None)
            if binding["review"]["target"]["serial"] != self.expected_printer_serial: raise print_review.ReviewInvalid()
            if used and self.service.get_job(used["job"])["state"] not in ("accepted","awaiting_execution","running"):
                raise print_review.ReviewInvalid()
            return True
        except (OSError, ValueError, ControllerError):
            self.service.clear_supervised_print(); return False

    def _preserve_fresh_connect_review(self):
        """Hold only the original bounded component observation; renew nothing."""
        held = self.connect_review_observation
        if (not self.review_observation_qualified or self.adapter != "connect" or not held or
                self.connect_process != held["process"] or self.service.clock() >= held["deadline"] or
                (self.cancel is not None and self.cancel.is_set())):
            return False
        with self.service.lock:
            captured, worker = self.service.print_review_context, self.service.worker
            if (not captured or not worker or worker["id"] != self.worker_id or captured["worker_id"] != self.worker_id or
                    not 0 <= self.service.clock()-worker["seen"] <= print_review.OBSERVATION_TTL or
                    not 0 <= self.service.clock()-captured["seen"] < print_review.OBSERVATION_TTL or
                    print_review.canonical(captured["value"]) != held["context"]):
                return False
            value = captured["value"]
            if (value["target"]["serial"] != self.expected_printer_serial or value["target"]["printer_id"] != self.printer_id or
                    not -5 <= self.service.wall()-timestamp(value["observation"]["observed_at"]) < print_review.OBSERVATION_TTL or
                    worker["printer"] != {"id":self.printer_id,"name":self.printer_label,"state":"unknown",
                        "observed_at":value["observation"]["observed_at"],"cloud_connected":None,
                        "identity":{"schema_version":1,"serial_sha256":hashlib.sha256(self.expected_printer_serial.encode()).hexdigest(),
                            "source":"connect_print_review_ui"}} or
                    any(worker["capabilities"].get(k) is not False for k in KINDS if k not in ("refresh_status","prepare_print"))):
                return False
            return True

    @_serialized_operation
    def refresh(self):
        if self.review_waiting.is_set():
            return self.last_diagnostic
        self.observation_thread.active = True
        try:
            recovery_was_idle = self._device_recovery_idle()
            result = self._refresh_primary()
            if recovery_was_idle and self.last_diagnostic and self.last_diagnostic.get("category") in {
                    "connect_inspection_failed", "connect_inspection_unavailable", "ambiguousApplication",
                    "applicationNotRunning"}:
                return self._recover_connect_device() or result
            if self.last_diagnostic and self.last_diagnostic.get("category") == "connect_selected_device_observed":
                self.recovery_attempts = 0
                self.next_device_recovery = 0
            return result
        finally:
            try:
                if not self.review_waiting.is_set():
                    self._refresh_chamber_light(background=True)
            finally:
                self.observation_thread.active = False

    def _device_recovery_idle(self):
        with self.service.lock:
            now = self.service.clock()
            def active(records, deadlines):
                # Missing/malformed deadlines fail closed. Expired immutable
                # records remain retained, but do not disable monitoring forever.
                return any(type(deadlines.get(key)) not in (int, float) or
                           not math.isfinite(deadlines[key]) or now < deadlines[key] for key in records)
            task_pending = (self.service.task_controls is not None and
                self.service.db.execute("SELECT 1 FROM task_control_requests WHERE state IN ('accepted','running') LIMIT 1").fetchone())
            return not (self.service.device_recovery_in_progress or self.service.print_review_context is not None or task_pending or
                self.service.supervised_print is not None or
                active(self.service.dispatch_authorizations, self.service.dispatch_deadlines) or
                active(self.service.supervised_authorizations, self.service.supervised_deadlines) or
                self.service.reconcile_claim is not None or self.service.reconcile_pending is not None or
                self.service.db.execute("SELECT 1 FROM jobs WHERE state IN ('accepted','awaiting_execution','running') LIMIT 1").fetchone())

    def _recover_connect_device(self):
        """Optional idle UI recovery under operation_lock, never job recovery.

        Historical uncertain jobs remain unchanged and continue fencing Print.
        This operation only opens/selects the monitor. It cannot dismiss Review.
        """
        if (not self.device_recovery_qualified or self.adapter != "connect" or
                self.review_waiting.is_set() or
                self.service.clock() < self.next_device_recovery or
                (self.cancel is not None and self.cancel.is_set())):
            return None
        with self.service.lock:
            if not self._device_recovery_idle():
                return None
            self.service.device_recovery_in_progress = True
        self.recovery_attempts = min(self.recovery_attempts + 1, 5)
        self.next_device_recovery = self.service.clock() + min(120, 5 * (2 ** self.recovery_attempts))
        try:
            response = self._request("recoverConnectSelectedDevice", fields={
                "expectedPrinterSerial": self.expected_printer_serial, "expectedPrinterLabel": self.printer_label})
            if response["ok"]:
                self._publish_connect_selected_device(response["result"], response.get("requestId"))
                self.recovery_attempts = 0
                self.next_device_recovery = 0
                return self.last_diagnostic
            return self.unavailable("connect_device_recovery_failed")
        except (SupervisorError, ControllerError):
            return self.unavailable("connect_device_recovery_failed")
        finally:
            with self.service.lock:
                self.service.device_recovery_in_progress = False

    def _refresh_primary(self):
        # Do not navigate/read About behind an explicitly authorized fresh review.
        # This does not renew its original observation time or infer hardware.
        if self._load_supervised_authorization():
            self.last_diagnostic = {"category":"owner_supervised_readiness","printer_status_published":False}
            return self.last_diagnostic
        if self._preserve_fresh_connect_review():
            self.last_diagnostic = {"category":"connect_review_observation_retained","printer_status_published":False,
                                    "observation_renewed":False,"physical_readiness_published":False}
            return self.last_diagnostic
        self.connect_review_observation = None
        try:
            response = self._request("capabilities")
            self.preparation_supported = (response["ok"] and response["result"].get("uiPreparationConfigured") is True and
                                          self._supports(response["result"], "stagePackage") and self._supports(response["result"], "inspectStage"))
            if self.adapter == "connect":
                if not response["ok"] or not self._supports(response["result"], "inspectConnectAbout"):
                    return self.unavailable("connect_inspection_unavailable")
                if self._supports(response["result"], "inspectConnectSelectedDevice"):
                    selected = self._request("inspectConnectSelectedDevice", fields={
                        "expectedPrinterSerial": self.expected_printer_serial, "expectedPrinterLabel": self.printer_label})
                    if selected["ok"]:
                        self._publish_connect_selected_device(selected["result"], selected.get("requestId"))
                        return self.last_diagnostic
                observed = self._request("inspectConnectAbout", fields={"expectedPrinterSerial": self.expected_printer_serial, "saveScreenshot": False})
                if not observed["ok"]:
                    return self.unavailable("connect_inspection_failed")
                self._publish_connect_identity(observed["result"], observed.get("requestId"))
                return self.last_diagnostic
            if not response["ok"] or not self._supports(response["result"], "inspectDevice"):
                return self.unavailable("device_inspection_unavailable")
            observed = self._request("inspectDevice", fields={"expectedPrinterLabel": self.printer_label})
            if not observed["ok"]:
                return self.unavailable("device_inspection_failed")
            self._publish_device(observed["result"], "device_scene_observed")
            return self.last_diagnostic
        except (SupervisorError, ControllerError) as error:
            return self.unavailable(str(error))

    def _lamp_request(self, command, **arguments):
        cancellation = self.cancel
        if arguments.get("background_observation") is True and command in {"capabilities", "inspectChamberLight"}:
            cancellation = _ObservationCancellation(self.cancel, self.review_waiting)
        return self.lamp_process.request(command, cancel=cancellation, **arguments)

    def _lamp_capabilities(self, *, control=False, background=False):
        if self.lamp_process is None or (control and not self.lamp_control_qualified):
            raise SupervisorError("lamp_control_unqualified")
        response = self._lamp_request("capabilities", **({"background_observation": True} if background else {}))
        payload = response.get("result")
        if (response.get("ok") is not True or not isinstance(payload, dict) or payload.get("mutationsEnabled") is not False or
                not self._supports(payload, "inspectChamberLight") or
                (control and (getattr(self.lamp_process, "lamp_control", False) is not True or
                    payload.get("lampControlConfigured") is not True or not self._supports(payload, "setChamberLight")))):
            raise SupervisorError("lamp_control_unqualified")
        return payload

    def _lamp_observation(self, response, *, request_id=None, mutation=False):
        payload = response.get("result")
        value = payload.get("chamberLight") if isinstance(payload, dict) else None
        keys = {"schemaVersion", "requestID", "printerID", "selectedPrinterLabelVerified", "onlineVerified", "state", "observedAt",
                "processID", "windowID", "inputAttempted", "desiredState", "initialState", "outcome"}
        if (not isinstance(payload, dict) or payload.get("evidence") != "chamber_light_observed" or
                ("mutationsEnabled" in payload and payload["mutationsEnabled"] is not False) or
                (mutation and payload.get("lampControlConfigured") is not True) or
                not isinstance(value, dict) or set(value) != keys or
                type(value["schemaVersion"]) is not int or value["schemaVersion"] != 1 or
                value["printerID"] != self.printer_id or value["selectedPrinterLabelVerified"] is not True or value["onlineVerified"] is not True or
                any(type(value[k]) is not int or value[k] <= 0 for k in ("processID", "windowID")) or
                type(value["inputAttempted"]) is not bool or value["initialState"] not in ("on", "off")):
            raise SupervisorError("lamp_observation_unqualified")
        try:
            correlated = str(uuid.UUID(value["requestID"]))
            expected = str(uuid.UUID(request_id or response["requestId"]))
        except (KeyError, ValueError, TypeError, AttributeError):
            raise SupervisorError("lamp_observation_unqualified") from None
        if correlated != expected:
            raise SupervisorError("lamp_observation_unqualified")
        if value["outcome"] == "unknown":
            if not mutation or value["inputAttempted"] is not True or value["state"] is not None or value["observedAt"] is not None:
                raise SupervisorError("lamp_observation_unqualified")
        else:
            if value["state"] not in ("on", "off") or not -1 <= self.service.wall() - timestamp(value["observedAt"]) < 15:
                raise SupervisorError("lamp_observation_unqualified")
            if not mutation and (response.get("ok") is not True or response.get("state") != "succeeded" or
                    value["outcome"] != "observed" or value["inputAttempted"] is not False or value["desiredState"] is not None or value["initialState"] != value["state"]):
                raise SupervisorError("lamp_observation_unqualified")
        return value

    def _publish_chamber_light(self, value, *, qualified):
        snapshot = {"schema_version": 1, "printer_id": value["printerID"],
            "name": self.printer_label,
            "state": value["state"], "observed_at": value["observedAt"], "process_id": value["processID"], "window_id": value["windowID"],
            "selected_printer_label_verified": True, "online_verified": True}
        self.service.publish_chamber_light(self.worker_id, snapshot, qualified=qualified)
        return snapshot

    def _read_chamber_light(self, *, background=False):
        response = self._lamp_request("inspectChamberLight", fields={"printerId": self.printer_id, "expectedPrinterLabel": self.printer_label},
                                      **({"background_observation": True} if background else {}))
        return self._lamp_observation(response)

    def acknowledge_print(self, job_id, raw):
        if not self.operation_lock.acquire(blocking=False):
            raise ControllerError("print_acknowledgment_busy", 409)
        try:
            return self.service.print_tracking.acknowledge(job_id, raw)
        finally:
            self.operation_lock.release()

    def acknowledge_chamber_light(self, job_id, raw):
        """Explicit lamp-only continuation; never issues an input or resolves Print."""
        if not self.lamp_control_qualified or self.lamp_process is None:
            raise ControllerError("capability_unavailable", 409)
        deadline = time.monotonic() + 5
        while True:
            if self.cancel is not None and self.cancel.is_set():
                raise ControllerError("chamber_light_acknowledgment_cancelled", 409)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ControllerError("chamber_light_acknowledgment_busy", 409)
            if self.operation_lock.acquire(timeout=min(remaining, 0.05)):
                break
        inspected = False
        try:
            replay = self.service.chamber_light_acknowledgment_preflight(job_id, raw, worker_id=self.worker_id, printer_id=self.printer_id)
            if replay is not None:
                return replay
            process, started, wall = self.lamp_process, self.service.clock(), self.service.wall()
            self._lamp_capabilities(control=True)
            inspected = True
            first = self._read_chamber_light()
            if self.cancel is not None and self.cancel.is_set():
                raise ControllerError("chamber_light_acknowledgment_cancelled", 409)
            last = self._read_chamber_light()
            if (self.lamp_process is not process or self.service.clock() < started or self.service.wall() < wall - 1 or
                    any(first[k] != last[k] for k in ("printerID", "processID", "windowID", "state")) or
                    timestamp(last["observedAt"]) < timestamp(first["observedAt"])):
                raise SupervisorError("lamp_observation_unqualified")
            if self.cancel is not None and self.cancel.is_set():
                raise ControllerError("chamber_light_acknowledgment_cancelled", 409)
            snapshot = self._publish_chamber_light(last, qualified=True)
            return self.service.record_chamber_light_acknowledgment(job_id, raw, worker_id=self.worker_id,
                printer_id=self.printer_id, snapshot=snapshot)
        except SupervisorError:
            if inspected:
                self.service.clear_chamber_light()
            raise ControllerError("chamber_light_acknowledgment_unavailable", 409) from None
        except ControllerError:
            if inspected:
                self.service.clear_chamber_light()
            raise
        finally:
            self.operation_lock.release()

    def _refresh_chamber_light(self, *, background=False):
        if self.lamp_process is None:
            self.service.clear_chamber_light()
            return
        if background and self.service.clock() < self.next_background_lamp_observation:
            return
        try:
            payload = self._lamp_capabilities(background=background)
            value = self._read_chamber_light(background=background)
            self._publish_chamber_light(value, qualified=bool(self.lamp_control_qualified and
                getattr(self.lamp_process, "lamp_control", False) is True and payload.get("lampControlConfigured") is True and self._supports(payload, "setChamberLight")))
            self.last_lamp_diagnostic = "chamber_light_observed"
        except (SupervisorError, ControllerError):
            self.service.clear_chamber_light()
            self.last_lamp_diagnostic = "chamber_light_unavailable"
            if background:
                self.next_background_lamp_observation = self.service.clock() + 30

    def _run_chamber_light(self, job, token):
        dispatched = False
        try:
            self._lamp_capabilities(control=True)
            self._publish_chamber_light(self._read_chamber_light(), qualified=True)
            if self.cancel is not None and self.cancel.is_set():
                raise SupervisorError("worker_cancelled")
            self.service.mark_running(job["id"], token)
            binding = self.service.authorize_chamber_light_dispatch(job["id"], token)
            dispatched = True  # durable binding exists before the one possible input
            response = self._lamp_request("setChamberLight", request_id=job["id"], fields={"printerId": job["printer_id"],
                "expectedPrinterLabel": self.printer_label, "parameters": job["parameters"]})
            value = self._lamp_observation(response, request_id=job["id"], mutation=True)
            details = {"schema_version": 1, "job_id": job["id"], "printer_id": value["printerID"], "desired_state": value["desiredState"],
                "initial_state": value["initialState"], "state": value["state"], "observed_at": value["observedAt"],
                "process_id": value["processID"], "window_id": value["windowID"], "input_attempted": value["inputAttempted"],
                "outcome": value["outcome"], "selected_printer_label_verified": True, "online_verified": True}
            if any(details[k] != v or type(details[k]) is not type(v) for k, v in binding.items()):
                raise SupervisorError("lamp_observation_unqualified")
            result = {"evidence": "chamber_light_observed", "details": details}
            if response.get("ok") is True and response.get("state") == "succeeded" and value["outcome"] in ("already_desired", "state_observed"):
                self.service.complete(job["id"], token, "succeeded", result)
                self._publish_chamber_light(value, qualified=True)
            elif response.get("ok") is False and response.get("state") == "uncertain" and value["outcome"] == "unknown":
                self.service.complete(job["id"], token, "uncertain", result, error="chamber_light_outcome_unknown")
                self.service.clear_chamber_light()
            else:
                raise SupervisorError("lamp_observation_unqualified")
        except (SupervisorError, ControllerError):
            self.service.clear_chamber_light()
            try:
                self.service.complete(job["id"], token, "uncertain" if dispatched else "failed", error="chamber_light_outcome_unknown" if dispatched else "chamber_light_unavailable")
            except ControllerError:
                pass
        return self.service.get_job(job["id"])

    def _connect_metadata(self, payload):
        if (payload.get("adapter") != {"id": CONNECT_ID, "version": CONNECT_VERSION} or
                type(payload.get("processID")) is not int or payload["processID"] <= 0 or
                type(payload.get("processStartedAt")) not in (int, float) or
                not math.isfinite(payload["processStartedAt"]) or payload["processStartedAt"] <= 0):
            raise SupervisorError("connect_metadata_unqualified")
        try:
            observed = timestamp(payload.get("observedAt"))
            if not -5 <= self.service.wall() - observed <= 30 or payload["processStartedAt"] > observed:
                raise SupervisorError("connect_observation_stale")
        except ControllerError:
            raise SupervisorError("connect_metadata_unqualified") from None
        return payload["processID"], payload["processStartedAt"]

    def _connect_identity(self, payload):
        identity = payload.get("deviceIdentity")
        if (not isinstance(identity, dict) or set(identity) != {"model", "serialSHA256", "firmware", "accessoryModels", "accessoryFirmware"} or
                identity["model"] != "H2C" or identity["serialSHA256"] != hashlib.sha256(self.expected_printer_serial.encode()).hexdigest()):
            raise SupervisorError("connect_identity_unqualified")
        versions = [identity["firmware"]]
        models, firmware = identity["accessoryModels"], identity["accessoryFirmware"]
        if (not isinstance(models, list) or not isinstance(firmware, list) or len(models) != len(firmware) or len(models) > 2 or
                any(not isinstance(v, str) or v not in ("AMS 2 Pro (1)", "AMS HT (1)") for v in models) or len(set(models)) != len(models)):
            raise SupervisorError("connect_identity_unqualified")
        versions.extend(firmware)
        if any(not isinstance(v, str) or re.fullmatch(r"[0-9]{2}(?:\.[0-9]{2}){3}", v) is None for v in versions):
            raise SupervisorError("connect_identity_unqualified")
        return identity

    def _publish_connect_selected_device(self, payload, request_id):
        """Fresh signed-UI selection only. Never infer telemetry, idle or Cloud."""
        process = self._connect_metadata(payload)
        outer = {"evidence", "adapter", "processID", "processStartedAt", "observedAt", "physicalCapabilities",
                 "mutationsEnabled", "artifactVerified", "mappingQualified", "printerCommandsExecuted", "selectedDevice"}
        keys = {"schemaVersion", "serialSHA256", "rendererRouteVerified", "selectedPrinterLabelVerified", "onlineReported", "sceneStable"}
        selected = payload.get("selectedDevice")
        if (set(payload) not in (outer, outer | {"taskObservation"}) or payload.get("evidence") != "connect_selected_device_observed" or
                any(payload.get(k) is not False for k in ("physicalCapabilities", "mutationsEnabled", "artifactVerified", "mappingQualified")) or
                type(payload.get("printerCommandsExecuted")) is not int or payload["printerCommandsExecuted"] != 0 or
                not isinstance(selected, dict) or set(selected) != keys or
                type(selected["schemaVersion"]) is not int or selected["schemaVersion"] != 1 or
                selected["serialSHA256"] != hashlib.sha256(self.expected_printer_serial.encode()).hexdigest() or
                any(selected[k] is not True for k in ("rendererRouteVerified", "selectedPrinterLabelVerified", "sceneStable")) or
                type(selected["onlineReported"]) is not bool):
            raise SupervisorError("connect_selection_unqualified")
        try:
            snapshot_id = str(uuid.UUID(request_id))
        except (ValueError, TypeError, AttributeError):
            raise SupervisorError("connect_selection_unqualified") from None
        self.connect_process = process
        allowed = {k: k == "refresh_status" and k in self.qualified_commands for k in KINDS}
        allowed["prepare_print"] = (selected["onlineReported"] and "prepare_print" in self.qualified_commands and self.preparation_supported)
        self.service.worker_update(self.worker_id, allowed, {"id": self.printer_id, "name": self.printer_label,
            "state": "unknown", "observed_at": payload["observedAt"], "cloud_connected": None,
            "identity": {"schema_version": 1, "serial_sha256": selected["serialSHA256"], "source": "connect_selected_device_ui"}})
        task = payload.get("taskObservation")
        if selected["onlineReported"] and task is not None:
            try:
                from .print_tracking import snapshot
                snapshot(task, serial=selected["serialSHA256"], process=process, now=self.service.wall())
                self.service.print_tracking.recover_journals(getattr(self.process,"stage_root",None))
                self.service.print_tracking.observe(self.worker_id, self.printer_id, task)
            except (print_review.ReviewInvalid, ValueError, TypeError, KeyError):
                self.service.print_tracking.samples.pop(self.printer_id, None)
        else:
            self.service.print_tracking.samples.pop(self.printer_id, None)
        self.last_diagnostic = {"category": "connect_selected_device_observed", "printer_status_published": True,
            "observation_kind": "connect_selected_device_ui", "target_identity_verified": True,
            "online_label_reported": selected["onlineReported"], "printer_report_time_verified": False, "snapshot_id": snapshot_id}

    def _publish_connect_identity(self, payload, request_id):
        process = self._connect_metadata(payload)
        self._connect_identity(payload)
        if (payload.get("evidence") != "connect_device_identity_observed" or payload.get("targetIdentityVerified") is not True or
                payload.get("physicalCapabilities") is not False or payload.get("artifactVerified") is not False or
                payload.get("mappingQualified") is not False or type(payload.get("printerCommandsExecuted")) is not int or payload["printerCommandsExecuted"] != 0):
            raise SupervisorError("connect_identity_unqualified")
        try:
            snapshot_id = str(uuid.UUID(request_id))
        except (ValueError, TypeError, AttributeError):
            raise SupervisorError("connect_identity_unqualified") from None
        self.connect_process = process
        allowed = {k: k == "refresh_status" and k in self.qualified_commands for k in KINDS}
        allowed["prepare_print"] = "prepare_print" in self.qualified_commands and self.preparation_supported
        self.service.worker_update(self.worker_id, allowed, {"id": self.printer_id, "name": self.printer_label,
            "state": "unknown", "observed_at": payload["observedAt"], "cloud_connected": None,
            "identity": {"schema_version": 1, "serial_sha256": payload["deviceIdentity"]["serialSHA256"], "source": "connect_about_ui"}})
        self.last_diagnostic = {"category": "connect_device_identity_observed", "printer_status_published": True,
                                "observation_kind": "connect_about_ui", "target_identity_verified": True,
                                "printer_report_time_verified": False, "snapshot_id": snapshot_id}
        return {"observation_kind": "connect_about_ui", "printer_report_time_verified": False,
                "observed_at": payload["observedAt"], "snapshot_id": snapshot_id}

    def _acquire_review_lock(self):
        deadline = time.monotonic() + CONNECT_REVIEW_LOCK_WAIT
        with self.review_waiter_lock:
            self.review_waiters += 1
            self.review_waiting.set()
        try:
            while True:
                if self.cancel is not None and self.cancel.is_set():
                    raise ControllerError("print_review_cancelled",409)
                remaining = deadline-time.monotonic()
                if remaining <= 0: return False
                if self.operation_lock.acquire(timeout=min(remaining,0.05)): return True
        finally:
            with self.review_waiter_lock:
                self.review_waiters -= 1
                if self.review_waiters == 0:
                    self.review_waiting.clear()

    def _failed_review_diagnostic(self, trace, error):
        """Best-effort internal JSON only; logging can never change the rejection."""
        try:
            code = _review_trace_token(getattr(error, "code", None), REVIEW_TRACE_CODES) or "review_failure"
            status = getattr(error, "status", 500)
            if type(status) is not int or not 400 <= status <= 599: status = 500
            rejection = _review_trace_token(trace.get("rejection_code"), REVIEW_TRACE_CODES) or code
            invocation = trace.get("invocation_id")
            try: invocation = str(uuid.UUID(invocation)) if isinstance(invocation,str) else None
            except (ValueError, AttributeError): invocation = None
            elapsed = time.monotonic()-trace["started"]
            if not math.isfinite(elapsed): elapsed = 0
            value = {"event":"failed_metadata_review","layer":trace["layer"] if trace["layer"] in REVIEW_TRACE_LAYERS else "admission",
                "invocation_id":invocation,"helper_invoked":trace["helper_invoked"] is True,
                "elapsed_seconds":round(min(120,max(0,elapsed)),6),"http_status":status,"http_code":code,
                "rejection_code":rejection,"helper_facts":_review_trace_facts(trace.get("response"))}
            self.last_review_diagnostic = value
            print(json.dumps(value,sort_keys=True,separators=(",",":"),allow_nan=False),file=sys.stderr,flush=True)
        except Exception:
            pass

    def prepare_existing_print_review(self, raw):
        trace = {"started":time.monotonic(),"layer":"lock","invocation_id":None,"helper_invoked":False,"response":None}
        try:
            return self._prepare_existing_print_review(raw, trace)
        except BaseException as error:
            self._failed_review_diagnostic(trace,error)
            raise

    def _prepare_existing_print_review(self, raw, trace):
        """One bounded metadata helper; optionally reobserve exactly approved choices."""
        if not self._acquire_review_lock():
            self.service.clear_print_review_context()
            raise ControllerError("print_review_worker_busy", 409)
        try:
            trace["layer"] = "admission"
            self.connect_review_observation = None
            self.service.clear_print_review_context()
            self.service.clear_supervised_print()
            if not self.review_observation_qualified or self.adapter != "connect":
                raise ControllerError("print_review_observation_unqualified", 409)
            requested = parse_json(raw)
            approved = requested.pop("approved_review", None)
            client = requested.pop("client_instance_id", None)
            if approved is not None or client is not None:
                try:
                    print_dispatch.reference(approved)
                    print_review.identifier(client)
                except print_review.ReviewInvalid:
                    raise ControllerError("invalid_print_review",400) from None
                if self.enrolled_app_instance_id is None:
                    raise ControllerError("supervised_print_check_unavailable",409)
                if client != self.enrolled_app_instance_id:
                    raise ControllerError("supervised_client_unenrolled",409)
            elif {"approved_review","client_instance_id"} & set(parse_json(raw)):
                raise ControllerError("invalid_print_review",400)
            intent = print_review.canonical(requested)
            body, job = self.service.resolved_preparation_for_review(intent, self.worker_id,
                trusted_printer_id=self.printer_id, allow_historical_uncertain=True)
            if body["printer_id"] != self.printer_id or (self.cancel is not None and self.cancel.is_set()):
                raise ControllerError("stale_printer_selection", 409)
            initial_process = self.connect_process
            initial_worker = print_review.canonical(self.service.worker)
            if approved is not None:
                original_review = self.service.approved_print_review(intent, approved, self.worker_id, initial_process, job)
                if original_review["paired_client_id"] not in (None,client):
                    raise ControllerError("supervised_client_unenrolled",409)
            navigation_id = str(uuid.uuid4())
            trace["invocation_id"] = navigation_id
            trace["layer"] = "helper_request"
            trace["helper_invoked"] = True
            values = body["parameters"]
            response = self._request("prepareConnectReview", request_id=navigation_id, fields={
                "stageRequestId": job["id"], "expectedPrinterSerial": self.expected_printer_serial,
                "expectedPrinterLabel": self.printer_label,
                "parameters": {"artifactId": job["artifact_id"], "artifactSHA256": values["artifact_sha256"],
                    "artifactBytes": values["artifact_byte_count"], "plateIndex": values["plate_index"],
                    "projectRevision": values["project_revision"]}})
            trace["response"] = response
            trace["layer"] = "helper_envelope"
            if (not isinstance(response, dict) or type(response.get("version")) is not int or response["version"] != 1 or
                    response.get("requestId") != navigation_id or response.get("ok") is not True or
                    response.get("state") != "succeeded" or response.get("error") is not None):
                raise SupervisorError("connect_review_unqualified")
            trace["layer"] = "context_decode"
            context = self._connect_review_context(response.get("result"), body, job, navigation_id)
            trace["layer"] = "final_binding"
            with self.service.lock:
                again_body, again_job = self.service.resolved_preparation_for_review(intent, self.worker_id,
                    trusted_printer_id=self.printer_id, verified_observed_at=context["observation"]["observed_at"],
                    allow_historical_uncertain=True)
                if (again_body != body or again_job != job or self.connect_process != initial_process or
                        print_review.canonical(self.service.worker) != initial_worker or self.service.print_review_context is not None or
                        (self.cancel is not None and self.cancel.is_set())):
                    raise ControllerError("prepared_stage_changed", 409)
                if approved is not None:
                    # The original record, including its blockers and old source
                    # time, is returned byte-for-byte; no replacement is issued.
                    review = self.service.approved_print_review(intent, approved, self.worker_id, initial_process, job, context=context)
                trace["layer"] = "publication"
                # Preserve only existing qualified observation/preparation bits.
                capabilities = {k: k in ("refresh_status", "prepare_print") and k in self.qualified_commands
                                and self.service.worker["capabilities"].get(k) is True for k in KINDS}
                self.service.worker_update(self.worker_id, capabilities, {"id": self.printer_id, "name": self.printer_label,
                    "state": "unknown", "observed_at": context["observation"]["observed_at"], "cloud_connected": None,
                    "identity": {"schema_version": 1, "serial_sha256": hashlib.sha256(context["target"]["serial"].encode()).hexdigest(),
                        "source": "connect_print_review_ui"}})
                self.service.publish_print_review_context(self.worker_id, context)
                if approved is None:
                    review = self.service.issue_print_review(intent)
                    self.service.bind_prepared_print_review(review, self.worker_id, initial_process, job)
                self.connect_review_observation = {"context":print_review.canonical(context),"process":initial_process,
                    "deadline":self.service.print_review_context["observation_deadline"]}
                if approved is None: return review
                granted = self._load_supervised_authorization()
            # status() reads the LAN print ledger (its own lock) before it takes
            # the service lock, so it is never called with the service lock held:
            # the ledger reads service state outside its lock, and nesting the
            # two in either order could deadlock. The review lock is still held,
            # and the gate is matched to this exact approval below.
            gate = self.service.status().get("supervised_print") if granted else None
            if gate is not None and (gate["print_review"] != approved or gate["client_instance_id"] != client):
                self.service.clear_supervised_print(); gate = None
            return {"review":review,"supervised_print":gate,
                    "readiness_blocker":None if gate is not None else "owner_supervised_readiness_unavailable"}
        except ControllerError:
            self.service.clear_print_review_context()
            self.service.clear_supervised_print()
            raise
        except (SupervisorError, print_review.ReviewInvalid, OSError, ValueError, TypeError, KeyError) as error:
            trace["rejection_code"] = error.args[0] if error.args and isinstance(error.args[0],str) else None
            self.service.clear_print_review_context()
            self.service.clear_supervised_print()
            raise ControllerError("print_review_observation_unqualified", 409) from None
        except BaseException:
            self.service.clear_print_review_context()
            self.service.clear_supervised_print()
            raise
        finally:
            self.operation_lock.release()

    def _connect_review_context(self, payload, body, job, navigation_id):
        keys = {"evidence", "adapter", "processID", "processStartedAt", "observedAt", "deviceIdentity", "packageStage",
                "selectedMappingObservation", "optionsObservation", "projectBinding", "reviewBinding", "physicalCapabilities",
                "mutationsEnabled", "artifactVerified", "targetIdentityVerified", "mappingQualified", "printerCommandsExecuted"}
        if not isinstance(payload, dict) or set(payload) != keys:
            raise SupervisorError("connect_review_unqualified")
        process = self._connect_metadata(payload)
        identity = self._connect_identity(payload)
        if (process != self.connect_process or not -5 <= self.service.wall() - timestamp(payload["observedAt"]) < print_review.OBSERVATION_TTL or
                payload["evidence"] != "connect_bound_review_observed" or payload["physicalCapabilities"] is not False or
                payload["mutationsEnabled"] is not True or payload["artifactVerified"] is not True or
                payload["targetIdentityVerified"] is not True or payload["mappingQualified"] is not False or
                type(payload["printerCommandsExecuted"]) is not int or payload["printerCommandsExecuted"] != 0):
            raise SupervisorError("connect_review_unqualified")
        values = body["parameters"]
        stage = {"artifactID": job["artifact_id"], "artifactSHA256": values["artifact_sha256"],
                 "artifactBytes": values["artifact_byte_count"], "stagedFilename": "stage-" + job["id"] + ".gcode.3mf",
                 "candidateBasis": "connectImportAttemptExactPreopenFilenameSummaryAndContinuousReview", "stagedFileVerified": True,
                 "uniqueImportedFilenameVerified": True, "instanceBindingVerified": True, "packageSummaryVerified": True,
                 "openRequestDelivered": False, "sendImplemented": False, "previewVerified": False,
                 "reviewPresented": True, "acceptanceConfirmed": False}
        mapping = {"amsID": "AMS-A", "slotID": "A1", "materialType": "PLA", "nozzleRack": "Main",
                   "hotendIdentifier": "R", "nozzleType": "Standard", "nozzleDiameterUM": 400}
        options = {"bedLeveling": "auto", "flowCalibration": "auto", "nozzleOffsetCalibration": "auto", "timelapse": False}
        proof = {"navigationRequestId": navigation_id, "stageRequestId": job["id"], "deviceCardCount": 1,
                 "expectedSerialRouteVerified": True, "selectedPrinterLabelVerified": True, "selectedPrinterCandidateCount": 1,
                 "sameLoadedArtifactVerified": True, "stageProcessBindingVerified": True, "reviewSettingsStable": True,
                 "loadedFileBindingScope":"exact_preopen_file_and_continuous_same_review", "noSendPerformed": True}
        for key, expected in (("packageStage", stage), ("selectedMappingObservation", mapping),
                              ("optionsObservation", options), ("reviewBinding", proof)):
            observed = payload[key]
            if not isinstance(observed, dict) or observed != expected or any(type(observed[k]) is not type(v) for k, v in expected.items()):
                raise SupervisorError("connect_review_binding_unqualified")
        project = payload["projectBinding"]
        if (not isinstance(project, dict) or set(project) != {"filamentIndex", "projectFilamentGroup", "logicalExtruder", "nozzleGroup", "plateSurface", "useAMS"}
                or any(type(project[k]) is not int or project[k] != v for k, v in (("filamentIndex", 0), ("projectFilamentGroup", 1), ("logicalExtruder", 2)))
                or type(project["nozzleGroup"]) is not int or not 0 <= project["nozzleGroup"] <= 255
                or project["plateSurface"] != "Textured PEI Plate" or project["useAMS"] is not True):
            raise SupervisorError("connect_review_project_unqualified")
        # These generations describe observed controller/UI facts and process
        # lifetime, never a vendor hardware lease, spool identity or pairing.
        def generation(kind, facts):
            return str(uuid.uuid5(uuid.NAMESPACE_URL, "connect-controller-observation/" + kind + "/" +
                                  print_review.canonical({"controller_session": self.service.session_id, "process": process, "facts": facts}).decode()))
        artifact = {"artifact_id": job["artifact_id"], "sha256": values["artifact_sha256"], "byte_count": values["artifact_byte_count"],
                    "plate_index": values["plate_index"], "project_revision": values["project_revision"]}
        context = {"schema_version": 1, "artifact": artifact,
            "adapter": {"id": CONNECT_ID, "version": CONNECT_VERSION, "session_generation": generation("adapter", payload["adapter"])},
            "target": {"printer_id": self.printer_id, "serial": self.expected_printer_serial, "model": identity["model"], "firmware": identity["firmware"],
                       "selection_generation": generation("selection", {"serial_sha256": identity["serialSHA256"], "label": self.printer_label}),
                       "hardware_generation": generation("device_ui", identity)},
            "mapping": [{"filament_index": project["filamentIndex"], "project_filament_group": project["projectFilamentGroup"],
                         "ams_id": mapping["amsID"], "slot_id": mapping["slotID"], "material_type": mapping["materialType"],
                         "slot_generation": generation("selected_slot_ui", mapping), "nozzle_side": "right", "hotend_identifier": mapping["hotendIdentifier"],
                         "rack_id": mapping["nozzleRack"], "nozzle_diameter_um": mapping["nozzleDiameterUM"], "nozzle_type": mapping["nozzleType"],
                         "nozzle_generation": generation("selected_nozzle_ui", {"mapping": mapping, "project": project})}],
            "options": {"plate_surface": project["plateSurface"], "bed_leveling": options["bedLeveling"], "flow_calibration": options["flowCalibration"],
                        "nozzle_offset_calibration": options["nozzleOffsetCalibration"], "timelapse": options["timelapse"], "use_ams": project["useAMS"]},
            "observation": {"id": navigation_id, "observed_at": payload["observedAt"], "source_reported_at": None,
                            "source": "connect_ui_controller_component_observations", "qualified": False, "freshness_method": "unqualified", "receipt_id": navigation_id},
            "blockers": ["component_observations_only", "material_mapping_unqualified", "physical_hardware_acceptance_pending"]}
        return print_review.validate_context(context)

    def _run_supervised_print(self, job, token):
        capabilities = self._request("capabilities")
        payload = capabilities.get("result") or {}
        if not capabilities.get("ok") or not self._supports(payload,"sendConnectReview") or payload.get("mutationsEnabled") is not True:
            self.service.complete(job["id"],token,"failed",error="unqualified_worker_command")
            return self.service.get_job(job["id"])
        self.service.mark_running(job["id"],token)
        snapshot = self.service.authorize_print_dispatch(job["id"],token)
        record = self.service.db.execute("SELECT binding,dispatched FROM job_supervised_print WHERE job=?",(job["id"],)).fetchone()
        if not record: raise SupervisorError("connect_print_unqualified")
        binding = json.loads(record["binding"])
        response = self._request("sendConnectReview",request_id=job["id"],fields={
            "stageRequestId":binding["gate"]["stage_request_id"],"expectedPrinterSerial":self.expected_printer_serial,
            "expectedPrinterLabel":self.printer_label,"printReview":snapshot,"supervisedReadiness":binding["gate"],
            "expectedProcess":{"process_id":binding["process"][0],"process_started_at":binding["process"][1]}})
        if not isinstance(response,dict) or response.get("requestId") != job["id"] or type(response.get("version")) is not int or response["version"] != 1:
            raise SupervisorError("connect_print_unqualified")
        result = response.get("result")
        try:
            state = print_dispatch.validate_outcome(result,binding,job["id"],record["dispatched"],self.service.wall())
            if type(response.get("ok")) is not bool or response.get("state") != state or response["ok"] != (state=="succeeded"):
                raise print_review.ReviewInvalid()
        except (print_review.ReviewInvalid,TypeError,KeyError):
            self.service.complete(job["id"],token,"uncertain",error="print_acceptance_unqualified")
        else:
            self.service.complete(job["id"],token,state,result,error="printer_acceptance_unverified" if state=="uncertain" else None)
        return self.service.get_job(job["id"])

    def _guarded_not_sent(self, job, token, error):
        record = self.service.db.execute("SELECT binding FROM job_supervised_print WHERE job=?",(job["id"],)).fetchone()
        if not record: raise SupervisorError("connect_print_unqualified")
        result = dispatch_authorization.not_sent(json.loads(record["binding"]),job["id"],utc(self.service.wall()))
        self.service.complete(job["id"],token,"failed",result,error=error)

    def _guarded_send_enabled(self):
        # Authorization issuance is nonactuating. Both independent owner-local
        # execution opt-ins must remain present immediately before invocation.
        return (self.adapter == "connect" and "print" in self.qualified_commands and
                getattr(self.process,"supervised_send",False) is True)

    def _run_guarded_print(self, job, token):
        invoked = False
        try:
            if not self._guarded_send_enabled():
                self._guarded_not_sent(job,token,"guarded_dispatch_unqualified")
                return self.service.get_job(job["id"])
            if self.cancel is not None and self.cancel.is_set():
                self._guarded_not_sent(job,token,"worker_cancelled")
                return self.service.get_job(job["id"])
            capabilities = self._request("capabilities")
            payload = capabilities.get("result") or {}
            if (capabilities.get("ok") is not True or not isinstance(payload,dict) or
                    not self._supports(payload,"sendConnectReview") or payload.get("mutationsEnabled") is not True or
                    payload.get("supervisedSendConfigured") is not True or not self._guarded_send_enabled()):
                self._guarded_not_sent(job,token,"guarded_dispatch_unqualified")
                return self.service.get_job(job["id"])
            self.service.mark_running(job["id"],token)
            snapshot = self.service.authorize_print_dispatch(job["id"],token)
            record = self.service.db.execute("SELECT binding,dispatched FROM job_supervised_print WHERE job=?",(job["id"],)).fetchone()
            if not record: raise SupervisorError("connect_print_unqualified")
            binding = json.loads(record["binding"])
            if (not self._guarded_send_enabled() or (self.cancel is not None and self.cancel.is_set())):
                self._guarded_not_sent(job,token,"guarded_dispatch_unqualified")
                return self.service.get_job(job["id"])
            # The consumed original owner/review and execution deadline are
            # durably stored before this single invocation. Never legacy fallback.
            invoked = True
            response = self._request("sendConnectReview",request_id=job["id"],fields={
                "mode":dispatch_authorization.MODE,"stageRequestId":binding["dispatch_authorization"]["stage_request_id"],
                "expectedPrinterSerial":self.expected_printer_serial,"expectedPrinterLabel":self.printer_label,
                "printReview":snapshot,"dispatchAuthorization":binding["dispatch_authorization"],
                "executionAuthorization":binding["execution_authorization"],
                "expectedProcess":{"process_id":binding["process"][0],"process_started_at":binding["process"][1]}})
            result = response.get("result") if isinstance(response,dict) else None
            try:
                state = dispatch_authorization.validate_outcome(result,binding,job["id"],record["dispatched"],self.service.wall())
                if (set(response)-{"version","requestId","ok","state","result","error"} or
                        type(response.get("version")) is not int or response["version"] != 1 or response.get("requestId") != job["id"] or
                        type(response.get("ok")) is not bool or response.get("state") != state or response["ok"] != (state == "succeeded") or
                        (state == "failed" and not isinstance(response.get("error"),str)) or
                        (state != "failed" and response.get("error") is not None)):
                    raise print_review.ReviewInvalid()
            except (print_review.ReviewInvalid,TypeError,KeyError,ValueError):
                self.service.complete(job["id"],token,"uncertain",error="print_acceptance_unqualified")
            else:
                self.service.complete(job["id"],token,state,result,
                    error="printer_acceptance_unverified" if state == "uncertain" else "worker_rejected" if state == "failed" else None)
        except (SupervisorError,ControllerError):
            try:
                if invoked:
                    self.service.complete(job["id"],token,"uncertain",error="worker_outcome_unknown")
                else:
                    self._guarded_not_sent(job,token,"guarded_dispatch_unqualified")
            except (SupervisorError,ControllerError):
                pass  # context/claim changes already left the ledger conservative
        # Consumed review choices remain in the ledger, but must not hold the
        # read-only Device observer on the Send page forever.
        self.service.clear_print_review_context()
        self.service.clear_supervised_print()
        return self.service.get_job(job["id"])

    def _run_motion(self, job, token):
        """Only an admitted durable binding may enter the qualified UI adapter."""
        try:
            bound = self.service.motion_binding(job["id"])
            runtime = self.service.motion_controls
            adapter = runtime.get_adapter() if runtime is not None else None
            if bound is None or adapter is None:
                self.service.complete(job["id"], token, "failed", error="motion_control_unavailable")
            else:
                # run_next already owns operation_lock. The adapter performs
                # current binding checks and the existing durable mark_running
                # before its one worker invocation; it never completes the job.
                outcome = adapter.execute_claim(self.service, job, token, bound, cancel=self.cancel)
                self.service.complete(job["id"], token, outcome.state, outcome.result, error=outcome.error)
        except Exception:
            try:
                current = self.service.get_job(job["id"])
                state = "uncertain" if current["state"] == "running" else "failed"
                self.service.complete(job["id"], token, state, error="motion_outcome_unknown" if state == "uncertain"
                                      else "motion_preparation_unavailable")
            except ControllerError:
                pass  # Lease/context retirement already preserves uncertainty.
        return self.service.get_job(job["id"])

    @_serialized_operation
    def run_next(self):
        if not self.qualified_commands:
            return None
        claim = self.service.claim_next(self.worker_id)
        if claim is None:
            return None
        job, token = claim["job"], claim["claim_token"]
        if job["kind"] == "set_chamber_light":
            return self._run_chamber_light(job, token)
        if job.get("mode") == dispatch_authorization.MODE:
            return self._run_guarded_print(job,token)
        if job["kind"] in ("home", "jog") and self.service.motion_binding_required(job["id"]):
            # A persisted binding never falls back to generic mutations if the
            # report runtime has disconnected or been removed since admission.
            # Like lamp control, the separately qualified Studio adapter may
            # serve a Connect primary which cannot qualify generic motion.
            return self._run_motion(job, token)
        if job["kind"] not in self.qualified_commands:
            self.service.complete(job["id"], token, "failed", error="unqualified_worker_command")
            return self.service.get_job(job["id"])
        try:
            if job["kind"] == "print" and self.adapter == "connect":
                return self._run_supervised_print(job, token)
            capabilities = self._request("capabilities")
            payload = capabilities.get("result", {})
            command = "stagePackage" if job["kind"] == "prepare_print" else job["kind"]
            if self.adapter == "connect" and job["kind"] == "refresh_status":
                command = "inspectConnectAbout"
            if (not capabilities["ok"] or not self._supports(payload, command) or
                    (job["kind"] == "prepare_print" and (payload.get("uiPreparationConfigured") is not True or not self._supports(payload, "inspectStage"))) or
                    (job["kind"] != "refresh_status" and payload.get("mutationsEnabled") is not True)):
                self.service.complete(job["id"], token, "failed", error="unqualified_worker_command")
                return self.service.get_job(job["id"])
            self.service.mark_running(job["id"], token)  # durable BEFORE possible UI event
            fields = {"printerId": job["printer_id"], "parameters": job["parameters"]}
            if job["kind"] == "refresh_status":
                fields["expectedPrinterLabel"] = self.printer_label
            if claim["artifact"]:
                fields["artifactPath"] = claim["artifact"]["path"]
            if job["kind"] == "prepare_print":
                try:
                    path = str(Path(claim["artifact"]["path"]).resolve(strict=True))
                except (OSError, RuntimeError):
                    raise SupervisorError("artifact_unavailable") from None
                fields = {"artifactPath": path, "parameters": self._stage_parameters(job)}
            if self.adapter == "connect":
                fields["expectedPrinterSerial"] = self.expected_printer_serial
                if job["kind"] == "refresh_status":
                    fields = {"expectedPrinterSerial": self.expected_printer_serial, "saveScreenshot": False}
            if job["kind"] == "print":
                fields["printReview"] = self.service.authorize_print_dispatch(job["id"], token)
            response = self._request(command, request_id=job["id"], fields=fields)
            if self.adapter == "connect" and job["kind"] == "prepare_print" and not response.get("ok"):
                _record_preparation_failure(command, response)
            result = response.get("result") or {}
            if self.adapter == "connect" and job["kind"] == "prepare_print" and response["ok"]:
                # Import delivery is not loaded-package proof. Only same-ID
                # inspectStage can qualify this preparation later.
                self.service.complete(job["id"], token, "uncertain", error="connect_import_outcome_unverified")
            elif self.adapter == "connect" and job["kind"] == "refresh_status" and response["ok"]:
                details = self._publish_connect_identity(result, response.get("requestId"))
                self.service.complete(job["id"], token, "succeeded", {"evidence": "status_observed", "details": details})
            elif job["kind"] == "prepare_print" and response["ok"]:
                self.service.complete(job["id"], token, "succeeded", self._stage_result(job, result))
            elif job["kind"] == "print" and response["ok"]:
                # A possible dispatch already occurred. An unqualified success
                # reply cannot establish acceptance or justify another start.
                self.service.complete(job["id"], token, "uncertain", error="print_acceptance_unqualified")
            elif response["ok"] and result.get("evidence") in EVIDENCE:
                filtered = {"evidence": result["evidence"]}
                if job["kind"] == "refresh_status":
                    filtered["details"] = self._publish_device(result, "status_observed")
                self.service.complete(job["id"], token, "succeeded", filtered)
            else:
                errors = STAGE_PREACTION_ERRORS if job["kind"] == "prepare_print" else PREACTION_ERRORS
                rejected_before_action = response.get("state") != "uncertain" and response.get("error") in errors
                state = "failed" if job["kind"] == "refresh_status" or rejected_before_action else "uncertain"
                self.service.complete(job["id"], token, state, error="worker_rejected" if rejected_before_action else "worker_outcome_unverified")
        except (SupervisorError, ControllerError) as error:
            # Even a transport error after dispatch cannot prove nothing happened.
            if self.adapter == "connect" and job["kind"] == "prepare_print":
                _record_preparation_failure("stagePackage", error=error)
            try:
                state = "failed" if job["kind"] == "refresh_status" else "uncertain"
                self.service.complete(job["id"], token, state, error="worker_outcome_unknown")
            except ControllerError:
                pass  # a lease/context change already made the ledger conservative
        completed = self.service.get_job(job["id"])
        if job["kind"] == "refresh_status" and completed["state"] != "succeeded":
            self.unavailable("device_reobservation_failed")
        return completed

    @staticmethod
    def _stage_parameters(job):
        return {"artifactId": job["artifact_id"], "artifactSHA256": job["parameters"]["artifact_sha256"],
                "artifactBytes": job["parameters"]["artifact_byte_count"]}

    @staticmethod
    def _stage_result(job, payload):
        observation = payload.get("packageStage")
        evidence = payload.get("evidence")
        if (evidence not in PREPARATION_EVIDENCE or not isinstance(observation, dict) or
                observation.get("artifactID") != job["artifact_id"] or
                observation.get("artifactSHA256") != job["parameters"]["artifact_sha256"] or
                type(observation.get("artifactBytes")) is not int or
                observation["artifactBytes"] != job["parameters"]["artifact_byte_count"] or
                observation.get("stagedFilename") != "stage-" + job["id"] + ".gcode.3mf" or
                observation.get("stagedFileVerified") is not True or
                observation.get("uniqueDocumentTitleVerified") is not True or
                observation.get("instanceBindingVerified") is not True or
                observation.get("candidateBasis") not in ("uniqueGeneratedDocumentTitle", "retainedInstanceLease") or
                observation.get("sendImplemented") is not False or
                observation.get("reviewPresented") is not (evidence == "print_review_observed") or
                (evidence == "print_review_observed" and observation.get("previewVerified") is not True)):
            raise SupervisorError("stage_evidence_unqualified")
        return {"evidence": evidence, "details": {"artifact_id": job["artifact_id"],
                "artifact_sha256": job["parameters"]["artifact_sha256"], "artifact_byte_count": job["parameters"]["artifact_byte_count"],
                "requested_plate_index": job["parameters"]["plate_index"], "printer_id": job["printer_id"],
                "stage_request_id": job["id"], "send_performed": False, "review_presented": evidence == "print_review_observed"}}

    @_serialized_operation
    def reconcile_next(self):
        claim = self.service.claim_reconciliation(self.worker_id)
        if claim is None:
            return None
        job, token = claim["job"], claim["claim_token"]
        result = None
        current_command = "inspectStage"
        try:
            # Exact same persisted request ID and artifact; NEVER dispatch Open.
            fields = {"parameters": self._stage_parameters(job)}
            if self.adapter == "connect":
                fields["expectedPrinterSerial"] = self.expected_printer_serial
            response = self._request("inspectStage", request_id=job["id"], fields=fields)
            if self.adapter == "connect" and not response["ok"]:
                _record_preparation_failure("inspectStage", response)
                current_command = "capabilities"
                capabilities = self._request("capabilities")
                if capabilities["ok"] and self._supports(capabilities.get("result", {}), "restoreConnectStage"):
                    current_command = "restoreConnectStage"
                    restored = self._request("restoreConnectStage", request_id=job["id"], fields=fields)
                    if not restored.get("ok"): _record_preparation_failure("restoreConnectStage", restored)
                    proof = restored.get("result")
                    expected = {"evidence": "retained_print_route_restored", "mutationsEnabled": True,
                                "physicalCapabilities": False, "printerCommandsExecuted": 0, "importInvoked": False}
                    if not restored["ok"] or not isinstance(proof, dict) or any(
                            type(proof.get(k)) is not type(v) or proof.get(k) != v for k,v in expected.items()):
                        raise SupervisorError("stage_restoration_unqualified")
                    current_command = "inspectStage"
                    response = self._request("inspectStage", request_id=job["id"], fields=fields)
                    if not response.get("ok"): _record_preparation_failure("inspectStage", response)
            payload = response.get("result")
            observation = payload.get("packageStage") if isinstance(payload, dict) else None
            if (response["ok"] and payload.get("mutationsEnabled") is False and
                    isinstance(observation, dict) and observation.get("openRequestDelivered") is False):
                result = self._connect_stage_result(job, response["result"]) if self.adapter == "connect" else self._stage_result(job, response["result"])
        except SupervisorError as error:
            if self.adapter == "connect": _record_preparation_failure(current_command, error=error)
        return self.service.complete_reconciliation(job["id"], token, result)

    def _connect_stage_result(self, job, payload):
        process = self._connect_metadata(payload)
        # After controller restart, only the pinned worker can recover the
        # original durable import/process binding. All strict inspection proof
        # below still applies, and inspection never publishes new readiness.
        if self.connect_process is not None and process != self.connect_process:
            raise SupervisorError("connect_stage_process_unqualified")
        observation = payload.get("packageStage")
        expected = {"artifactID": job["artifact_id"], "artifactSHA256": job["parameters"]["artifact_sha256"],
                    "artifactBytes": job["parameters"]["artifact_byte_count"], "stagedFilename": "stage-" + job["id"] + ".gcode.3mf",
                    "candidateBasis": "connectImportAttemptAndUniqueFilenameSummary", "stagedFileVerified": True,
                    "uniqueImportedFilenameVerified": True, "instanceBindingVerified": True, "packageSummaryVerified": True,
                    "openRequestDelivered": False, "sendImplemented": False, "previewVerified": False,
                    "reviewPresented": False, "acceptanceConfirmed": False}
        if (payload.get("evidence") != "package_opened" or payload.get("mutationsEnabled") is not False or
                payload.get("physicalCapabilities") is not False or payload.get("mappingQualified") is not False or payload.get("artifactVerified") is not True or
                not isinstance(observation, dict) or any(observation.get(k) != v or type(observation.get(k)) is not type(v) for k, v in expected.items()) or
                "uniqueDocumentTitleVerified" in observation):
            raise SupervisorError("connect_stage_evidence_unqualified")
        return {"evidence": "package_opened", "details": {"artifact_id": job["artifact_id"],
                "artifact_sha256": job["parameters"]["artifact_sha256"], "artifact_byte_count": job["parameters"]["artifact_byte_count"],
                "requested_plate_index": job["parameters"]["plate_index"], "printer_id": job["printer_id"],
                "stage_request_id": job["id"], "send_performed": False, "review_presented": False}}
