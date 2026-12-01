"""Trusted read-only worker -> camera source cache; no automatic activation.

Compose with the existing verified WorkerProcess.request callable, under the
supervisor's operation lock. poll_once makes one bounded inspectCameraSource
request; observe_source only reads the cache and never invokes worker/UI/network.
The label-to-serial association is owner configuration, not discovered proof.
On retirement a new epoch is retained: recovery requires the owner to construct
a new CameraProvider using binding. An old provider cannot silently rearm.
"""
from datetime import datetime
import math
import re
import threading
import time
import unicodedata
import uuid

from .camera import CameraBinding, CameraSourceObservation

MAX_SOURCE_AGE = 15.0
CLOCK_TOLERANCE = 0.25
MAX_SNAPSHOT_IDS = 65536
APPLICATION_VERSION = "02.08.02.61"
SOURCE_KEYS = {"snapshotID", "initialSnapshotID", "capturedAt", "identity", "selectedPrinterLabel",
               "goLiveState", "onlineVerified", "noConnectionErrorBannerVerified", "bindingEvidence",
               "serialDiscovered", "videoFrameVerified", "inputAttempted"}
IDENTITY_KEYS = {"processID", "processStartedAt", "windowID", "windowFrame", "applicationVersion"}


def _number(value):
    return type(value) in (int, float) and math.isfinite(value)


def _uuid(value):
    try:
        return type(value) is str and str(uuid.UUID(value)) == value
    except (ValueError, TypeError, AttributeError):
        return False


def _moment(value):
    if type(value) is not str or re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z", value) is None:
        raise ValueError()
    return datetime.fromisoformat(value[:-1] + "+00:00").timestamp()


class CameraSourceObserver:
    """Fixed owner binding and cached source evidence, not an HTTP parser.

    Constructor and cache reads perform no observation. Request must be the
    signed/owned, bounded worker transport; arbitrary client dictionaries are
    not an attestation. Each poll owns a fresh request UUID and receipt sequence.
    The current worker serializes capture times to whole seconds: two successes
    in one capture second cannot extend freshness and the second is rejected.
    Snapshot history is bounded without eviction; exhaustion needs a new
    explicitly constructed observer/source epoch, never permits old replay.
    """
    def __init__(self, *, request, expected_printer_label, printer_id, serial_sha256,
                 source_session_id, wall=time.time, monotonic=time.monotonic):
        if (not callable(request) or not callable(wall) or not callable(monotonic) or
                type(expected_printer_label) is not str or
                not 1 <= len(expected_printer_label.encode("utf-8")) <= 256 or
                expected_printer_label.strip() != expected_printer_label or
                any(unicodedata.category(c) in {"Cc", "Cf"} for c in expected_printer_label)):
            raise ValueError("invalid_camera_observer_configuration")
        self._binding = CameraBinding(printer_id, serial_sha256, source_session_id)
        self._request, self._label = request, expected_printer_label
        self._wall, self._monotonic = wall, monotonic
        self._lock, self._poll_lock = threading.RLock(), threading.Lock()
        self._observation = self._receipt = self._identity = None
        self._last_capture = self._last_receipt = None
        self._snapshots = set()
        self._sequence = self._generation = 0
        self._retired = self._closed = False
        self.last_result = "waiting_for_source_observation"

    @property
    def binding(self):
        with self._lock:
            return self._binding

    def _retire(self, reason, *, close=False):
        self._observation = self._receipt = self._identity = None
        self._generation += 1
        if not self._retired:
            old = self._binding
            self._binding = CameraBinding(old.printer_id, old.serial_sha256, str(uuid.uuid4()))
        self._retired = True
        self._closed = self._closed or close
        self.last_result = reason
        return False

    def close(self):
        with self._lock:
            return self._retire("camera_observer_closed", close=True)

    def _clocks(self):
        wall, mono = self._wall(), self._monotonic()
        if not all(_number(x) and x >= 0 for x in (wall, mono)):
            raise ValueError()
        return wall, mono

    @staticmethod
    def _elapsed(before, after):
        wall_delta, mono_delta = after[0]-before[0], after[1]-before[1]
        if wall_delta < 0 or mono_delta < 0 or abs(wall_delta-mono_delta) > CLOCK_TOLERANCE:
            raise ValueError()

    def observe_source(self):
        """Fast hook for CameraProvider; original capture time never restamped."""
        with self._lock:
            if self._closed or self._observation is None:
                return None
            try:
                clocks = self._clocks()
                self._elapsed(self._receipt, clocks)
                if not (0 <= clocks[0]-self._last_capture <= MAX_SOURCE_AGE and
                        0 <= clocks[1]-self._observation.observed_monotonic <= MAX_SOURCE_AGE):
                    raise ValueError()
            except (ValueError, TypeError, OverflowError, OSError):
                self._retire("camera_source_stale_or_clock_changed")
                return None
            return self._observation

    def _validate(self, response, request_id, started, received):
        if (type(response) is not dict or set(response) != {"version", "requestId", "ok", "state", "result"} or
                type(response["version"]) is not int or response["version"] != 1 or
                response["requestId"] != request_id or response["ok"] is not True or response["state"] != "succeeded"):
            raise ValueError()
        result = response["result"]
        if (type(result) is not dict or set(result) != {"evidence", "cameraSource", "mutationsEnabled"} or
                result["evidence"] != "camera_source_observed" or result["mutationsEnabled"] is not False):
            raise ValueError()
        source = result["cameraSource"]
        if (type(source) is not dict or set(source) != SOURCE_KEYS or
                source["selectedPrinterLabel"] != self._label or source["goLiveState"] != "on" or
                source["bindingEvidence"] != "operator_configured_label" or
                any(source[key] is not True for key in ("onlineVerified", "noConnectionErrorBannerVerified")) or
                any(source[key] is not False for key in ("serialDiscovered", "videoFrameVerified", "inputAttempted"))):
            raise ValueError()
        snapshots = (source["initialSnapshotID"], source["snapshotID"])
        if not all(_uuid(x) for x in snapshots) or snapshots[0] == snapshots[1] or any(x in self._snapshots for x in snapshots):
            raise ValueError()
        capture = _moment(source["capturedAt"])
        if (not _number(capture) or not 0 <= received[0]-capture <= MAX_SOURCE_AGE or
                capture < started[0]-1 or received[1]-(received[0]-capture) < 0 or
                (self._last_capture is not None and capture <= self._last_capture)):
            raise ValueError()
        identity = source["identity"]
        if type(identity) is not dict or set(identity) != IDENTITY_KEYS:
            raise ValueError()
        if (type(identity["processID"]) is not int or not 0 < identity["processID"] < 2**31 or
                type(identity["windowID"]) is not int or not 0 < identity["windowID"] < 2**32 or
                not _number(identity["processStartedAt"]) or not 0 < identity["processStartedAt"] <= capture or
                identity["applicationVersion"] != APPLICATION_VERSION):
            raise ValueError()
        frame = identity["windowFrame"]  # Foundation CGRect Codable: [[x,y],[width,height]].
        if (type(frame) is not list or len(frame) != 2 or
                any(type(pair) is not list or len(pair) != 2 for pair in frame) or
                any(not _number(value) or abs(value) > 1_000_000 for pair in frame for value in pair) or
                frame[1] != [1598, 965]):
            raise ValueError()
        stable = (identity["processID"], identity["processStartedAt"], identity["windowID"],
                  tuple(frame[0]), tuple(frame[1]), identity["applicationVersion"], source["selectedPrinterLabel"])
        return capture, stable, snapshots

    def poll_once(self):
        """One request, no retry. Caller owns supervisor operation serialization.

        Cache reads stay nonblocking while the bounded request runs. close(),
        expiry or a competing poll invalidates its token and suppresses a late
        success. All failures expose fixed categories, never raw worker content.
        """
        if not self._poll_lock.acquire(blocking=False):
            with self._lock:
                return self._retire("camera_observer_poll_busy")
        try:
            with self._lock:
                if self._closed:
                    return False
                generation = self._generation
                self._sequence += 1
                sequence = self._sequence
                try:
                    started = self._clocks()
                    if self._last_receipt is not None:
                        self._elapsed(self._last_receipt, started)
                except (ValueError, TypeError, OverflowError, OSError):
                    return self._retire("camera_source_stale_or_clock_changed")
            request_id = str(uuid.uuid4())
            try:
                response = self._request("inspectCameraSource", request_id=request_id,
                                         fields={"expectedPrinterLabel": self._label})
            except Exception:
                with self._lock:
                    return self._retire("camera_source_request_failed")
            with self._lock:
                if self._closed or generation != self._generation:
                    return False
                try:
                    received = self._clocks()
                    self._elapsed(started, received)
                    if self._last_receipt is not None:
                        self._elapsed(self._last_receipt, received)
                        if received[1] <= self._last_receipt[1]:
                            raise ValueError()
                    self._last_receipt = received
                    capture, identity, snapshots = self._validate(response, request_id, started, received)
                    if len(self._snapshots) + 2 > MAX_SNAPSHOT_IDS:
                        return self._retire("camera_snapshot_history_exhausted", close=True)
                    self._snapshots.update(snapshots)
                    self._last_capture = capture
                    if self._identity is not None and identity != self._identity:
                        return self._retire("camera_source_changed")
                    self._identity = identity
                    original_monotonic = received[1]-(received[0]-capture)
                    self._observation = CameraSourceObservation(self._binding, sequence, original_monotonic)
                    self._receipt = received
                    self._retired = False
                    self.last_result = "camera_source_observed"
                    return True
                except (ValueError, TypeError, KeyError, OverflowError, OSError):
                    return self._retire("camera_source_unqualified")
        finally:
            self._poll_lock.release()
