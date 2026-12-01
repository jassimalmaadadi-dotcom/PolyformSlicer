"""Offline cache/worker boundary tests; no subprocess, UI, socket or credentials."""
import contextlib
import copy
from datetime import datetime, timezone
import io
import threading
import unittest
from unittest.mock import patch
import uuid

from controller.server.camera import CameraError, CameraProvider
from controller.server.camera_observer import CameraSourceObserver


class Clock:
    def __init__(self):
        self.wall = 1_700_000_000.5
        self.mono = 100.5
    def tick(self, seconds=2):
        self.wall += seconds
        self.mono += seconds


class CameraObserverTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.calls = []
        self.change = lambda response: response
        self.observer = self.make()

    def response(self, request_id):
        return {"version": 1, "requestId": request_id, "ok": True, "state": "succeeded", "result": {
            "evidence": "camera_source_observed", "mutationsEnabled": False, "cameraSource": {
                "snapshotID": str(uuid.uuid4()), "initialSnapshotID": str(uuid.uuid4()),
                "capturedAt": datetime.fromtimestamp(self.clock.wall, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "identity": {"processID": 123, "processStartedAt": 1_699_000_000.25, "windowID": 456,
                             "windowFrame": [[0, 30], [1598, 965]], "applicationVersion": "02.08.02.61"},
                "selectedPrinterLabel": "Synthetic Printer", "goLiveState": "on", "onlineVerified": True,
                "noConnectionErrorBannerVerified": True, "bindingEvidence": "operator_configured_label",
                "serialDiscovered": False, "videoFrameVerified": False, "inputAttempted": False}}}

    def request(self, command, *, request_id, fields):
        self.calls.append((command, request_id, copy.deepcopy(fields)))
        return self.change(self.response(request_id))

    def make(self, **kwargs):
        config = dict(request=self.request, expected_printer_label="Synthetic Printer", printer_id="synthetic-printer",
                      serial_sha256="a"*64, source_session_id=str(uuid.uuid4()),
                      wall=lambda: self.clock.wall, monotonic=lambda: self.clock.mono)
        config.update(kwargs)
        return CameraSourceObserver(**config)

    def poll(self):
        self.clock.tick()
        return self.observer.poll_once()

    @staticmethod
    def source(response):
        return response["result"]["cameraSource"]

    def test_construction_and_cache_reads_never_invoke_worker(self):
        for _ in range(3):
            self.assertIsNone(self.observer.observe_source())
        self.assertEqual(self.calls, [])
        self.assertTrue(self.observer.poll_once())
        observed = self.observer.observe_source()
        self.assertEqual(observed.binding, self.observer.binding)
        self.assertEqual(observed.binding.serial_sha256, "a"*64)
        self.assertEqual(observed.binding.printer_id, "synthetic-printer")
        self.assertEqual(observed.sequence, 1)
        self.assertEqual(observed.observed_monotonic, 100, "The original whole-second capture stays half a second old")
        self.clock.tick(3)
        for _ in range(3):
            self.assertEqual(self.observer.observe_source(), observed)
        self.assertEqual(len(self.calls), 1)
        command, request_id, fields = self.calls[0]
        self.assertEqual(command, "inspectCameraSource")
        self.assertEqual(str(uuid.UUID(request_id)), request_id)
        self.assertEqual(fields, {"expectedPrinterLabel": "Synthetic Printer"})

    def test_new_captures_advance_receipts_without_changing_binding(self):
        self.assertTrue(self.poll())
        first = self.observer.observe_source()
        self.assertTrue(self.poll())
        second = self.observer.observe_source()
        self.assertEqual(first.binding, second.binding)
        self.assertGreater(second.sequence, first.sequence)
        self.assertGreater(second.observed_monotonic, first.observed_monotonic)
        self.assertNotEqual(self.calls[0][1], self.calls[1][1])

    def test_request_latency_does_not_restamp_capture(self):
        def delayed(response):
            self.clock.tick(7)
            return response
        self.change = delayed
        self.assertTrue(self.observer.poll_once())
        self.assertEqual(self.observer.observe_source().observed_monotonic, 100)
        self.clock.tick(7.6)
        self.assertIsNone(self.observer.observe_source())

    def test_stale_cache_retires_epoch_and_never_queries_or_revives(self):
        self.assertTrue(self.poll()); old = self.observer.binding
        self.clock.tick(15)
        self.assertIsNone(self.observer.observe_source())
        retired = self.observer.binding
        self.assertNotEqual(old, retired)
        self.assertIsNone(self.observer.observe_source()); self.assertEqual(retired, self.observer.binding)
        self.assertEqual(len(self.calls), 1)
        self.assertTrue(self.poll())
        self.assertEqual(self.observer.observe_source().binding, retired)

    def test_worker_error_off_and_exception_clear_old_success(self):
        def failed(response):
            return {"version": 1, "requestId": response["requestId"], "ok": False,
                    "state": "failed", "error": "cameraSourceOff"}
        def off(response):
            self.source(response)["goLiveState"] = "off"; return response
        def throws(_):
            raise RuntimeError("SYNTHETIC-SECRET-MUST-NOT-APPEAR")
        for change in (failed, off, throws):
            with self.subTest(change=change.__name__):
                self.observer = self.make(); self.change = lambda r: r
                self.assertTrue(self.poll()); before = self.observer.binding
                self.change = change
                output = io.StringIO()
                with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                    self.assertFalse(self.poll())
                self.assertEqual(output.getvalue(), "")
                self.assertIsNone(self.observer.observe_source()); self.assertNotEqual(before, self.observer.binding)
                self.assertNotIn("SECRET", self.observer.last_result)

    def test_exact_success_envelope_and_honest_claims_required(self):
        cases = [("result", "mutationsEnabled", True), ("result", "evidence", "video_verified"),
                 ("source", "serialDiscovered", True), ("source", "videoFrameVerified", True),
                 ("source", "inputAttempted", True), ("source", "onlineVerified", 1),
                 ("source", "noConnectionErrorBannerVerified", False), ("source", "bindingEvidence", "discovered"),
                 ("source", "selectedPrinterLabel", "Other Printer"), ("source", "extra", "not-allowed"),
                 ("root", "version", True), ("root", "requestId", str(uuid.uuid4())),
                 ("root", "state", "uncertain"), ("root", "ok", 1), ("root", "error", None)]
        for location, key, value in cases:
            with self.subTest(location=location, key=key):
                self.observer = self.make(); self.change = lambda r: r
                self.assertTrue(self.poll())
                def change(response):
                    target = response if location == "root" else response["result"] if location == "result" else self.source(response)
                    target[key] = value; return response
                self.change = change
                self.assertFalse(self.poll()); self.assertIsNone(self.observer.observe_source())

    def test_missing_fields_and_malformed_containers_fail_closed(self):
        for path, key in [("root", "requestId"), ("result", "mutationsEnabled"), ("source", "initialSnapshotID"), ("source", "identity")]:
            self.observer = self.make()
            def change(response):
                target = response if path == "root" else response["result"] if path == "result" else self.source(response)
                del target[key]; return response
            self.change = change
            self.assertFalse(self.poll()); self.assertIsNone(self.observer.observe_source())
        for malformed in (None, [], "not-a-worker-envelope", {"ok": True}):
            self.observer = self.make(); self.change = lambda _, value=malformed: value
            self.assertFalse(self.poll())

    def test_two_distinct_canonical_snapshots_and_history_replay_checks(self):
        for variant in ("same", "invalid", "repeat_initial", "repeat_final", "cross_reuse"):
            self.observer = self.make(); saved = []
            def initial(response):
                saved.append(copy.deepcopy(self.source(response))); return response
            self.change = initial; self.assertTrue(self.poll())
            def replay(response):
                source = self.source(response)
                if variant == "same": source["initialSnapshotID"] = source["snapshotID"]
                elif variant == "invalid": source["snapshotID"] = "not-a-uuid"
                elif variant == "repeat_initial": source["initialSnapshotID"] = saved[0]["initialSnapshotID"]
                elif variant == "repeat_final": source["snapshotID"] = saved[0]["snapshotID"]
                else: source["snapshotID"] = saved[0]["initialSnapshotID"]
                return response
            self.change = replay; self.assertFalse(self.poll(), variant)
            self.assertIsNone(self.observer.observe_source())

    def test_process_launch_window_and_position_replacement_retire_old_provider(self):
        for field, replacement in [("processID", 124), ("processStartedAt", 1_699_000_001.25),
                                   ("windowID", 457), ("windowFrame", [[1, 30], [1598, 965]])]:
            with self.subTest(field=field):
                self.observer = self.make(); self.change = lambda r: r
                self.assertTrue(self.poll()); old_binding = self.observer.binding
                # Exercise the real provider's identity check without creating a decoder.
                provider = object.__new__(CameraProvider)
                provider.observe_source = self.observer.observe_source; provider.source_age = 15; provider.observation = None
                provider._observe(old_binding, self.clock.mono)
                def change(response):
                    self.source(response)["identity"][field] = replacement; return response
                self.change = change
                self.assertFalse(self.poll()); self.assertEqual(self.observer.last_result, "camera_source_changed")
                retired = self.observer.binding; self.assertNotEqual(old_binding, retired)
                self.assertTrue(self.poll(), "A genuinely new recheck can populate the retired epoch")
                self.assertEqual(self.observer.binding, retired)
                with self.assertRaises(CameraError) as error: provider._observe(old_binding, self.clock.mono)
                self.assertEqual(error.exception.code, "camera_source_changed")

    def test_unsupported_identity_geometry_and_types_rejected(self):
        for key, value in [("processID", True), ("processID", 0), ("processID", 2**31),
                           ("windowID", 0), ("windowID", 2**32), ("processStartedAt", float("nan")),
                           ("processStartedAt", self.clock.wall+100), ("applicationVersion", "future-version"),
                           ("windowFrame", [[0, 30], [1600, 965]]), ("windowFrame", [[float("inf"), 30], [1598, 965]]),
                           ("windowFrame", {"x": 0, "y": 30, "width": 1598, "height": 965})]:
            with self.subTest(key=key, value=value):
                self.observer = self.make()
                def change(response):
                    self.source(response)["identity"][key] = value; return response
                self.change = change; self.assertFalse(self.poll())

    def test_stale_future_non_iso_and_unchanged_capture_reject(self):
        for stamp in ("2020-01-01T00:00:00Z", "2099-01-01T00:00:00Z", "2026-01-01", None):
            self.observer = self.make()
            def change(response): self.source(response)["capturedAt"] = stamp; return response
            self.change = change; self.assertFalse(self.poll())
        self.change = lambda r: r; self.observer = self.make()
        self.assertTrue(self.observer.poll_once()); self.clock.tick(.1)
        self.assertFalse(self.observer.poll_once(), "New UUIDs in the same capture second do not renew evidence")
        self.assertIsNone(self.observer.observe_source())

    def test_response_captured_before_request_cannot_be_replayed_with_new_ids(self):
        def old(response):
            self.source(response)["capturedAt"] = datetime.fromtimestamp(self.clock.wall-2, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            return response
        self.change = old; self.assertFalse(self.poll())

    def test_wall_clock_jump_rollback_and_monotonic_rollback_retire_cache(self):
        for wall, mono in [(1, 0), (-1, 0), (0, -1), (float("nan"), 0)]:
            self.clock = Clock(); self.observer = self.make(); self.change = lambda r: r
            self.assertTrue(self.poll()); self.clock.wall += wall; self.clock.mono += mono
            self.assertIsNone(self.observer.observe_source())

    def test_clock_change_during_request_cannot_be_hidden_by_fresh_capture(self):
        def changed(response): self.clock.wall += 1; return response
        self.change = changed; self.assertFalse(self.poll()); self.assertIsNone(self.observer.observe_source())

    def test_close_during_request_suppresses_late_success_and_future_requests(self):
        def closes(response): self.observer.close(); return response
        self.change = closes
        self.assertFalse(self.poll()); self.assertIsNone(self.observer.observe_source())
        calls = len(self.calls); self.assertFalse(self.poll()); self.assertEqual(len(self.calls), calls)

    def test_competing_poll_retires_and_suppresses_inflight_success_without_second_request(self):
        entered, release = threading.Event(), threading.Event()
        def blocked(response):
            entered.set()
            if not release.wait(2): raise RuntimeError("synthetic_timeout")
            return response
        self.change = blocked
        result = []
        thread = threading.Thread(target=lambda: result.append(self.observer.poll_once()))
        thread.start()
        try:
            self.assertTrue(entered.wait(1)); self.assertFalse(self.observer.poll_once())
            self.assertIsNone(self.observer.observe_source()); self.assertEqual(len(self.calls), 1)
        finally:
            release.set(); thread.join(2)
        self.assertFalse(thread.is_alive()); self.assertEqual(result, [False])

    def test_snapshot_history_is_bounded_without_replay_permitting_eviction(self):
        with patch("controller.server.camera_observer.MAX_SNAPSHOT_IDS", 2):
            self.assertTrue(self.poll()); self.assertFalse(self.poll())
            self.assertEqual(self.observer.last_result, "camera_snapshot_history_exhausted")
            calls = len(self.calls); self.assertFalse(self.poll()); self.assertEqual(len(self.calls), calls)

    def test_configuration_rejects_ambiguous_or_unqualified_bindings(self):
        for fields in ({"request": None}, {"expected_printer_label": " Synthetic Printer"},
                       {"expected_printer_label": ""}, {"expected_printer_label": "Printer\n"},
                       {"serial_sha256": "raw-serial"}, {"printer_id": "bad/id"}, {"source_session_id": "not-uuid"}):
            with self.subTest(fields=fields), self.assertRaises(ValueError): self.make(**fields)


if __name__ == "__main__":
    unittest.main()
