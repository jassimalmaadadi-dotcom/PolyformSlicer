"""Isolated domain/ledger tests. No official app, network, or physical inputs."""
from dataclasses import FrozenInstanceError, replace
import json
from pathlib import Path
import tempfile
import threading
import unittest
import uuid

from controller.server.drying_control import (
    Action, AMSKind, AMSUnit, Confirmation, DialogEvidence, DryingBinding,
    DryingControlAdapter, DryingError, DryingPreset, DryingSnapshot, DryState,
    DrySubstate, Observed, OfficialOrigin, PrintUse, ReportedSettings, Slot,
    StartRequest, report_progress, review_drying,
)
from controller.server.service import ControllerService, utc


def identifier():
    return str(uuid.uuid4())


class SyntheticOfficialIO:
    """A test double, deliberately not a qualified production IO adapter."""
    def __init__(self, case):
        self.case = case
        self.calls = []
        self.inputs = []
        self.preparation_hook = self.inspection_hook = self.input_hook = None
        self.report = lambda: case.report(DryState.DRYING, matching=True)

    def observe(self, *, deadline):
        self.calls.append("observe")
        self.case.advance(0.01)
        if not self.inputs:
            return self.case.snapshot
        # Each synthetic received packet has a new revision. Tests can override
        # this to supply unchanged or out-of-order actual report evidence.
        return self.report()

    def prepare(self, review, request_id, *, deadline, cancelled):
        self.calls.append("prepare")
        self.case.advance(0.01)
        recipe = review.recipe
        dialog = DialogEvidence(
            request_id, review.review_id, review.generation, review.snapshot.binding.value,
            review.snapshot.catalog_generation, "owned-dialog-11", "verified-start-or-stop",
            self.case.now, review.action, True,
            None if recipe is None else recipe.preset.preset_id,
            None if recipe is None else recipe.preset.filament_type,
            None if recipe is None else recipe.temperature_c,
            None if recipe is None else recipe.duration_hours,
            None if recipe is None else recipe.rotate_spools)
        return self.preparation_hook(dialog) if self.preparation_hook else dialog

    def inspect(self, dialog, *, deadline):
        self.calls.append("inspect")
        self.case.advance(0.01)
        dialog = replace(dialog, observed_monotonic=self.case.now)
        return self.inspection_hook(dialog) if self.inspection_hook else dialog

    def invoke(self, dispatch, *, deadline):
        self.calls.append("invoke")
        self.case.assertEqual(self.case.service.get_job(dispatch.request_id)["state"], "running")
        self.inputs.append(dispatch)
        if self.input_hook:
            self.input_hook(dispatch)


class DryingControlTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.now, self.wall = 100.0, 1_800_000_000.0
        self.controller_id = identifier()
        self.path = Path(self.temp.name) / "state"
        self.service = ControllerService(self.path, self.controller_id, clock=lambda: self.now, wall=lambda: self.wall)
        self.addCleanup(lambda: self.service.close())
        from test_controller import SyntheticAuthenticatedIdentityMonitor
        fixture = self
        class ClockView:
            @property
            def wall_time(self): return fixture.wall
            @property
            def monotonic(self): return fixture.now
        self.identity_monitor = SyntheticAuthenticatedIdentityMonitor(self.service, ClockView(), serial="a" * 64)
        self.identity_monitor.report()
        self.service._native_model_sink = self.identity_monitor
        self.addCleanup(self.identity_monitor.close)
        self.service.worker_update("synthetic-worker", {"ams_dry_start": True, "ams_dry_stop": True},
            {"id": "synthetic-printer", "name": "Synthetic H2C", "state": "idle", "observed_at": utc(self.wall), "cloud_connected": True,
             "identity": {"schema_version": 1, "serial_sha256": "a" * 64, "source": "connect_selected_device_ui"}})
        self.preset = DryingPreset("source-preset", "PETG", (60, 65, 45, 50), (6, 8, 12, 12),
                                  frozenset((AMSKind.PRO, AMSKind.HT)), 70, 50, 80)
        self.binding = DryingBinding("synthetic-printer", "a" * 64, self.service.session_id, identifier(), 1, 1,
            AMSUnit(AMSKind.PRO, 0), OfficialOrigin("synthetic.official.app", "source-qualified-build", 500, 1700000000, 30, "qualified-layout"))
        at = lambda value: Observed(value, self.now)
        self.snapshot = DryingSnapshot(10, 2, True, at(self.binding), at(True), at(True), at(False),
            at(DryState.OFF), at(DrySubstate.OFF), at(()), at(PrintUse.IDLE),
            at(tuple(Slot(i, False, None) for i in range(4))), at((self.preset,)), at(None))
        self.request = StartRequest(self.preset.preset_id, 60, 6, True)
        self.io = SyntheticOfficialIO(self)
        self.cancel = threading.Event()
        self.adapter = self.make_adapter()

    def advance(self, seconds):
        self.now += seconds
        self.wall += seconds

    def make_adapter(self):
        return DryingControlAdapter(self.io, monotonic=lambda: self.now, sleep=self.advance,
                                    preparation_timeout=2, observation_timeout=0.1, poll_interval=0.025)

    def review(self, action=Action.START, request=None):
        return review_drying(action, self.snapshot, now=self.now, generation=3,
                             request=(self.request if request is None else request) if action == Action.START else None)

    def confirm(self, review):
        return Confirmation(review.review_id, review.generation, True, True, True)

    def claim(self, review):
        params = {"ams_id": str(review.snapshot.binding.value.unit.unit_id)}
        if review.action == Action.START:
            params.update(temperature_c=review.recipe.temperature_c, duration_minutes=review.recipe.duration_hours * 60)
        body = {"id": identifier(), "controller_id": self.controller_id, "session_id": self.service.session_id,
                "kind": "ams_dry_" + review.action.value, "printer_id": self.binding.printer_id, "parameters": params}
        self.service.submit(json.dumps(body).encode())
        return self.service.claim_next("synthetic-worker")

    def run_claim(self, review=None, confirmation=None, claim=None, adapter=None):
        review = review or self.review()
        claim = claim or self.claim(review)
        return (adapter or self.adapter).execute_claim(self.service, claim["job"], claim["claim_token"],
                                                     review, confirmation or self.confirm(review), cancel=self.cancel)

    def report(self, state, *, matching=False, revision=None, state_at=None, settings_at=None):
        settings = ReportedSettings(self.preset.filament_type, self.request.temperature_c, self.request.duration_hours) if matching else None
        return replace(self.snapshot, revision=(10 + len(self.io.calls)) if revision is None else revision,
                       state=Observed(state, self.now if state_at is None else state_at),
                       reported_settings=Observed(settings, self.now if settings_at is None else settings_at))

    def assertError(self, code, call):
        with self.assertRaises(DryingError) as caught:
            call()
        self.assertEqual(caught.exception.code, code)

    def test_pro_and_ht_have_distinct_physical_id_and_temperature_ranges(self):
        for kind, unit_id, accepted, rejected in ((AMSKind.PRO, 0, (45, 65), (44, 66)), (AMSKind.HT, 128, (45, 85), (44, 86))):
            self.snapshot = replace(self.snapshot, binding=Observed(replace(self.binding, unit=AMSUnit(kind, unit_id)), self.now),
                                    slots=Observed(tuple(Slot(i, False, None) for i in range(kind.slot_count)), self.now))
            for temperature in accepted:
                self.assertEqual(self.review(request=replace(self.request, temperature_c=temperature)).recipe.temperature_c, temperature)
            for temperature in rejected:
                self.assertError("drying_temperature_out_of_range", lambda: self.review(request=replace(self.request, temperature_c=temperature)))
        for unit in (AMSUnit(AMSKind.PRO, 128), AMSUnit(AMSKind.HT, 0), AMSUnit(AMSKind.HT, 153), AMSUnit(AMSKind.PRO, True)):
            self.snapshot = replace(self.snapshot, binding=Observed(replace(self.binding, unit=unit), self.now))
            self.assertError("drying_invalid_unit", self.review)

    def test_integer_hours_and_exact_minutes_never_round_or_accept_bool(self):
        for value in (0, 25, 1.5, True):
            self.assertError("drying_duration_out_of_range", lambda: self.review(request=replace(self.request, duration_hours=value)))
        for value in (1, 24):
            self.assertEqual(self.review(request=replace(self.request, duration_hours=value)).recipe.duration_hours, value)
        for minutes in (30, 90, 1441, True, 60.0):
            self.assertError("drying_duration_out_of_range", lambda: StartRequest.from_minutes("preset", 60, minutes, False))
        self.assertEqual(StartRequest.from_minutes("preset", 60, 1440, False).duration_hours, 24)
        for temperature in (True, 60.0):
            self.assertError("drying_temperature_out_of_range", lambda: self.review(request=replace(self.request, temperature_c=temperature)))

    def test_start_only_off_or_cooling_and_cooling_warning_is_retained(self):
        for state in DryState:
            self.snapshot = replace(self.snapshot, state=Observed(state, self.now))
            if state in (DryState.OFF, DryState.COOLING):
                self.assertEqual("cooling_is_not_cold" in self.review().warnings, state == DryState.COOLING)
            else:
                self.assertError("drying_invalid_start_state", self.review)

    def test_stop_does_not_require_start_recipe_but_rejects_off_cooling_stopping(self):
        missing = Observed(None, None)
        self.snapshot = replace(self.snapshot, substate=missing, cannot_dry_reasons=missing, print_use=missing,
                                slots=missing, eligible_presets=missing, reported_settings=missing)
        for state in DryState:
            self.snapshot = replace(self.snapshot, state=Observed(state, self.now))
            if state in (DryState.CHECKING, DryState.DRYING, DryState.ERROR, DryState.HEATER_OUT_OF_CONTROL):
                review = self.review(Action.STOP)
                self.assertIsNone(review.recipe)
                self.assertIn("cooling_is_not_cold", review.warnings)
            else:
                self.assertError("drying_invalid_stop_state", lambda: self.review(Action.STOP))

    def test_each_required_field_has_its_own_freshness(self):
        original = self.snapshot
        for name in ("binding", "present", "remote_drying", "upgrading", "state", "substate", "cannot_dry_reasons", "print_use", "slots", "eligible_presets"):
            field = getattr(original, name)
            for at, code in ((None, "drying_missing_evidence"), (69.9, "drying_stale_evidence"), (101, "drying_invalid_clock"), (float("nan"), "drying_invalid_clock")):
                self.snapshot = replace(original, **{name: Observed(field.value, at)})
                self.assertError(code, self.review)
        self.snapshot = replace(original, state=Observed(DryState.OFF, 70))
        self.assertEqual(self.review().action, Action.START)

    def test_disconnected_missing_capability_and_upgrade_block_without_ui(self):
        original = self.snapshot
        for fields, code in (({"connected": False}, "drying_disconnected"),
                             ({"present": Observed(False, 100)}, "drying_unsupported_capability"),
                             ({"remote_drying": Observed(False, 100)}, "drying_unsupported_capability"),
                             ({"upgrading": Observed(True, 100)}, "drying_upgrading"),
                             ({"cannot_dry_reasons": Observed((6,), 100)}, "drying_firmware_prevents_start")):
            self.snapshot = replace(original, **fields)
            self.assertError(code, self.review)
        self.assertEqual(self.io.calls, [])

    def test_catalog_is_authoritative_and_ambiguous_or_incomplete_preset_rejected(self):
        self.assertError("drying_preset_not_eligible", lambda: self.review(request=replace(self.request, preset_id="other")))
        for presets in ((self.preset, self.preset), (replace(self.preset, softening_c=float("nan")),),
                        (replace(self.preset, temperatures_c=(45,)),), (replace(self.preset, filament_type="bad\nmaterial"),)):
            self.snapshot = replace(self.snapshot, eligible_presets=Observed(presets, 100))
            self.assertError("drying_incomplete_preset", self.review)

    def test_inserted_material_limits_and_printing_limits_apply_to_every_slot(self):
        slots = tuple(Slot(i, i == 3, self.preset if i == 3 else None) for i in range(4))
        self.snapshot = replace(self.snapshot, slots=Observed(slots, 100))
        self.assertEqual(self.review().recipe.temperature_c, 60)
        self.snapshot = replace(self.snapshot, slots=Observed(slots[:3] + (Slot(3, True, None),), 100))
        self.assertError("drying_unknown_inserted_material", self.review)
        self.snapshot = replace(self.snapshot, slots=Observed(slots[:3] + (Slot(3, True, replace(self.preset, heat_distortion_c=55)),), 100))
        self.assertError("drying_material_heat_limit", self.review)
        self.snapshot = replace(self.snapshot, slots=Observed(slots, 100), print_use=Observed(PrintUse.SELECTED_UNIT_PRINTING, 100))
        self.assertError("drying_printing_temperature_limit", self.review)
        self.assertEqual(self.review(request=replace(self.request, temperature_c=45)).recipe.temperature_c, 45)

    def test_complete_slots_and_actual_physical_contents_review_are_distinct(self):
        review = self.review()
        self.assertIn("review_all_physical_contents", review.warnings)
        self.assertIn("arrange_spools_for_rotation", review.warnings)
        bad = replace(self.confirm(review), all_physical_contents_reviewed=False)
        outcome = self.run_claim(review, bad)
        self.assertEqual((outcome.state, outcome.error, self.io.calls), ("failed", "drying_not_confirmed", []))
        self.snapshot = replace(self.snapshot, slots=Observed((Slot(0, False, None),) * 4, 100))
        self.assertError("drying_incomplete_slots", self.review)

    def test_print_use_without_inserted_material_is_inconsistent(self):
        self.snapshot = replace(self.snapshot, print_use=Observed(PrintUse.SELECTED_UNIT_PRINTING, 100))
        self.assertError("drying_inconsistent_print_use", self.review)

    def test_review_is_immutable_and_confirmation_must_match_generation(self):
        review = self.review()
        claim = self.claim(review)
        with self.assertRaises(FrozenInstanceError):
            review.recipe.temperature_c = 45
        for confirmation in (replace(self.confirm(review), review_id=identifier()),
                             replace(self.confirm(review), review_generation=2),
                             replace(self.confirm(review), explicitly_confirmed=False),
                             replace(self.confirm(review), rotation_storage_reviewed=False)):
            outcome = self.run_claim(review, confirmation, claim=claim)
            self.assertFalse(outcome.input_attempted)
        self.assertEqual(self.io.calls, [])

    def test_start_requires_reported_drying_and_exact_received_settings(self):
        review = self.review()
        claim = self.claim(review)
        outcome = self.run_claim(review, claim=claim)
        self.assertEqual((outcome.state, outcome.progress, len(self.io.inputs)), ("succeeded", "drying_with_matching_settings_reported", 1))
        details = outcome.service_result()["details"]
        self.assertEqual(details["recipe"], {"preset_id": "source-preset", "filament_type": "PETG", "temperature_c": 60, "duration_hours": 6, "rotate_spools": True})
        self.assertFalse(details["causality_proven"])
        self.assertFalse(details["enclosure_cold_proven"])
        self.service.complete(claim["job"]["id"], claim["claim_token"], outcome.state, outcome.service_result())
        self.assertEqual(self.service.get_job(claim["job"]["id"])["state"], "succeeded")

    def test_stop_observes_cooling_distinct_from_off_and_never_claims_cold(self):
        self.snapshot = replace(self.snapshot, state=Observed(DryState.DRYING, 100))
        review = self.review(Action.STOP)
        self.io.report = lambda: self.report(DryState.COOLING)
        outcome = self.run_claim(review)
        self.assertEqual((outcome.state, outcome.observed_state, outcome.progress), ("succeeded", DryState.COOLING, "cooling_reported"))
        self.assertFalse(outcome.service_result()["details"]["enclosure_cold_proven"])
        self.assertEqual(report_progress(outcome.dispatch, self.report(DryState.OFF), now=self.now)[0], "off_reported")

    def test_start_local_timer_and_merged_report_revision_do_not_prove_hardware_state(self):
        # Official UI could already say Drying/Stopping; no new state field was received.
        self.io.report = lambda: self.report(DryState.DRYING, matching=True, state_at=100)
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.progress, len(self.io.inputs)), ("uncertain", "awaiting_received_state", 1))
        self.assertIsNone(outcome.service_result())

    def test_stop_local_stopping_timer_and_cooling_label_do_not_prove_a_report(self):
        self.snapshot = replace(self.snapshot, state=Observed(DryState.DRYING, 100))
        self.io.report = lambda: self.report(DryState.COOLING, state_at=100)
        outcome = self.run_claim(self.review(Action.STOP))
        self.assertEqual((outcome.state, outcome.progress), ("uncertain", "awaiting_received_state"))

    def test_new_drying_state_with_old_settings_remains_unknown(self):
        self.io.report = lambda: self.report(DryState.DRYING, matching=True, settings_at=100)
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.progress), ("uncertain", "drying_without_matching_settings"))

    def test_wrong_material_temperature_hours_or_boolean_settings_do_not_succeed(self):
        outcome = self.run_claim()
        self.assertEqual(outcome.state, "succeeded")
        for settings in (ReportedSettings("PLA", 60, 6), ReportedSettings("PETG", 61, 6),
                         ReportedSettings("PETG", 60, 7), ReportedSettings("PETG", True, 6)):
            report = replace(self.report(DryState.DRYING), reported_settings=Observed(settings, self.now))
            self.assertEqual(report_progress(outcome.dispatch, report, now=self.now)[0], "drying_without_matching_settings")

    def test_checking_is_progress_not_a_completed_start(self):
        self.io.report = lambda: self.report(DryState.CHECKING)
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.progress), ("uncertain", "checking_reported"))
        self.assertEqual(len(self.io.inputs), 1)

    def test_stopping_is_progress_not_cooling_or_off(self):
        self.snapshot = replace(self.snapshot, state=Observed(DryState.DRYING, 100))
        self.io.report = lambda: self.report(DryState.STOPPING)
        outcome = self.run_claim(self.review(Action.STOP))
        self.assertEqual((outcome.state, outcome.progress, outcome.observed_state), ("uncertain", "stopping_reported", DryState.STOPPING))
        self.assertEqual(len(self.io.inputs), 1)

    def test_stop_can_finish_with_an_actual_off_report(self):
        self.snapshot = replace(self.snapshot, state=Observed(DryState.DRYING, 100))
        self.io.report = lambda: self.report(DryState.OFF)
        outcome = self.run_claim(self.review(Action.STOP))
        self.assertEqual((outcome.state, outcome.progress), ("succeeded", "off_reported"))

    def test_heater_fault_remains_unknown_and_does_not_automatically_issue_stop(self):
        self.io.report = lambda: self.report(DryState.HEATER_OUT_OF_CONTROL)
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.progress, outcome.error), ("uncertain", "fault_reported", "drying_fault_reported"))
        self.assertEqual(len(self.io.inputs), 1)

    def test_new_connection_after_input_is_unknown(self):
        review = self.review()
        def changed_report():
            report = self.report(DryState.DRYING, matching=True)
            changed = replace(self.binding, connection_id=identifier())
            return replace(report, binding=Observed(changed, self.now))
        self.io.report = changed_report
        outcome = self.run_claim(review)
        self.assertEqual((outcome.state, outcome.error), ("uncertain", "drying_context_changed"))
        self.assertEqual(len(self.io.inputs), 1)

    def test_different_type_with_same_display_number_cannot_satisfy_original_unit(self):
        def changed_report():
            report = self.report(DryState.DRYING, matching=True)
            # Pro 0 and HT 128 both display as unit 1 in desktop labels.
            return replace(report, binding=Observed(replace(self.binding, unit=AMSUnit(AMSKind.HT, 128)), self.now))
        self.io.report = changed_report
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("uncertain", "drying_context_changed", 1))

    def test_new_drying_report_cannot_regress_after_checking_revision(self):
        reports = iter((lambda: self.report(DryState.CHECKING, revision=12),
                        lambda: self.report(DryState.DRYING, matching=True, revision=11)))
        self.io.report = lambda: next(reports)()
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("uncertain", "drying_report_reordered", 1))

    def test_repeated_report_revision_cannot_refresh_actual_state_timestamp(self):
        self.io.report = lambda: self.report(DryState.CHECKING, revision=12)
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error), ("uncertain", "drying_report_reordered"))

    def test_old_revision_or_preinput_report_cannot_be_success(self):
        old_report = self.report(DryState.DRYING, matching=True, revision=10)
        self.io.report = lambda: old_report
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.progress), ("uncertain", "awaiting_new_report"))

    def test_each_binding_change_before_input_invalidates_review(self):
        review = self.review()
        claim = self.claim(review)
        changed_bindings = (replace(self.binding, printer_id="different"), replace(self.binding, serial_sha256="b" * 64),
            replace(self.binding, connection_id=identifier()), replace(self.binding, selection_generation=2),
            replace(self.binding, unit_generation=2), replace(self.binding, unit=AMSUnit(AMSKind.PRO, 1)),
            replace(self.binding, origin=replace(self.binding.origin, process_id=501)),
            replace(self.binding, origin=replace(self.binding.origin, process_started_at=1700000001)),
            replace(self.binding, origin=replace(self.binding.origin, window_id=31)))
        for binding in changed_bindings:
            self.snapshot = replace(review.snapshot, binding=Observed(binding, self.now))
            outcome = self.run_claim(review, claim=claim)
            self.assertEqual((outcome.state, outcome.error), ("failed", "drying_context_changed"))
        self.assertEqual(self.io.inputs, [])

    def test_catalog_material_or_state_change_during_dialog_preparation_blocks_input(self):
        review = self.review()
        def change(dialog):
            self.snapshot = replace(self.snapshot, catalog_generation=3)
            return dialog
        self.io.preparation_hook = change
        outcome = self.run_claim(review)
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("failed", "drying_context_changed", 0))

    def test_wrong_dialog_owner_generation_recipe_rotation_or_disabled_input_block(self):
        review = self.review()
        claim = self.claim(review)
        for change in ({"request_id": identifier()}, {"review_id": identifier()}, {"review_generation": 4},
                       {"preset_id": "other"}, {"temperature_c": 61}, {"duration_hours": 7},
                       {"rotate_spools": False}, {"input_enabled": False}, {"observed_monotonic": 99}):
            self.io.preparation_hook = lambda d, fields=change: replace(d, **fields)
            outcome = self.run_claim(review, claim=claim)
            self.assertEqual(outcome.state, "failed")
        self.assertEqual(self.io.inputs, [])

    def test_replaced_dialog_or_target_control_on_final_inspection_blocks_input(self):
        self.io.inspection_hook = lambda d: replace(d, dialog_id="unowned-dialog")
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("failed", "drying_dialog_unqualified", 0))

    def test_preparation_deadline_never_falls_through_to_input(self):
        def delay(dialog):
            self.advance(3)
            return dialog
        self.io.preparation_hook = delay
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("failed", "drying_timeout", 0))

    def test_cancel_before_work_or_after_preparation_is_definitely_before_input(self):
        self.cancel.set()
        review = self.review()
        claim = self.claim(review)
        outcome = self.run_claim(review, claim=claim)
        self.assertEqual((outcome.state, outcome.error, self.io.calls), ("failed", "drying_cancelled", []))
        self.cancel.clear()
        def cancel(dialog):
            self.cancel.set()
            return dialog
        self.io.preparation_hook = cancel
        outcome = self.run_claim(review, claim=claim)
        self.assertEqual((outcome.state, outcome.input_attempted, len(self.io.inputs)), ("failed", False, 0))

    def test_cancel_immediately_after_durable_gate_prevents_input(self):
        original = self.service.mark_running
        def gate(*args):
            original(*args)
            self.cancel.set()
        self.service.mark_running = gate
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("failed", "drying_cancelled", 0))

    def test_cancel_after_input_is_unknown_and_never_retried(self):
        self.io.input_hook = lambda _: self.cancel.set()
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.input_attempted, len(self.io.inputs)), ("uncertain", True, 1))

    def test_lost_input_reply_is_unknown_no_retry_and_no_success_evidence(self):
        def fail(_):
            raise OSError("synthetic private details must not be returned")
        self.io.input_hook = fail
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("uncertain", "drying_outcome_unknown", 1))
        self.assertIsNone(outcome.service_result())

    def test_existing_durable_gate_rejects_same_id_in_new_adapter_without_io(self):
        review = self.review()
        claim = self.claim(review)
        first = self.run_claim(review, claim=claim)
        self.assertEqual(first.state, "succeeded")
        count = len(self.io.calls)
        second = self.run_claim(review, claim=claim, adapter=self.make_adapter())
        self.assertEqual((second.state, second.error, len(self.io.inputs)), ("failed", "drying_job_not_claimed", 1))
        self.assertEqual(len(self.io.calls), count)

    def test_controller_restart_keeps_same_physical_request_nonreplayable(self):
        review = self.review()
        claim = self.claim(review)
        self.assertEqual(self.run_claim(review, claim=claim).state, "succeeded")
        self.service.close()
        self.service = ControllerService(self.path, self.controller_id, clock=lambda: self.now, wall=lambda: self.wall)
        self.assertEqual(self.service.get_job(claim["job"]["id"])["state"], "uncertain")
        second = self.run_claim(review, claim=claim, adapter=self.make_adapter())
        self.assertEqual(second.state, "failed")
        self.assertEqual(len(self.io.inputs), 1)

    def test_job_parameter_mismatch_and_stale_token_never_invoke(self):
        review = self.review()
        claim = self.claim(review)
        bad_job = {**claim["job"], "parameters": {**claim["job"]["parameters"], "temperature_c": 45}}
        outcome = self.adapter.execute_claim(self.service, bad_job, claim["claim_token"], review, self.confirm(review))
        self.assertEqual((outcome.state, outcome.error, self.io.calls), ("failed", "drying_job_mismatch", []))
        outcome = self.adapter.execute_claim(self.service, claim["job"], "wrong-token", review, self.confirm(review))
        self.assertEqual((outcome.state, outcome.input_attempted, len(self.io.inputs)), ("failed", False, 0))

    def test_report_callback_failure_after_input_is_uncertain(self):
        def fail():
            raise OSError("synthetic report transport failure")
        self.io.report = fail
        outcome = self.run_claim()
        self.assertEqual((outcome.state, outcome.error, len(self.io.inputs)), ("uncertain", "drying_outcome_unknown", 1))


if __name__ == "__main__":
    unittest.main()
