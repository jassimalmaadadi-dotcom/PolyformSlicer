"""Synthetic source-shaped reports only; no UI, MQTT, printer, or actuation."""
from dataclasses import FrozenInstanceError, replace
import json
import threading
import unittest
import uuid

from controller.server.loaded_filament import (EditAttempt, FilamentError, MAX_AGE,
    MAX_REPORT_BYTES, Metadata, SlotBinding, SlotReports, review_edit)
from controller.server.task_observation import TaskStreamReceipt


class LoadedFilamentTests(unittest.TestCase):
    def setUp(self):
        self.now, self.wall, self.sequence = 100.0, 1_800_000_000.0, 0
        self.binding = SlotBinding("synthetic-printer", "a" * 64, str(uuid.uuid4()),
                                   0, 3, "b" * 64, 1, 2, 3)
        self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
        self.tray = {"id": "1", "tag_uid": "0000000000000000", "tray_uuid": "0",
                     "tray_info_idx": "GFA00", "setting_id": "GFSA00_22", "tray_type": "PLA",
                     "tray_color": "218959FF", "nozzle_temp_min": "190", "nozzle_temp_max": "240"}
        self.desired = Metadata("GFG99", "GFS-synthetic", "PETG", "FFFFFFFF", 220, 260)
        self.inputs, self.claims, self.claimed = [], [], set()
        self.ledger_lock = threading.Lock()
        self.receive()

    def advance(self, delta=.1):
        self.now += delta
        self.wall += delta

    def packet(self, tray=None, *, binding=None):
        binding = binding or self.binding
        return {"print": {"command": "push_status", "ams": {
            "tray_exist_bits": format(1 << binding.presence_bit, "x"),
            "ams": [{"id": str(binding.ams_id), "info": format(binding.ams_type, "x"),
                     "tray": [dict(self.tray if tray is None else tray, id=str(binding.slot_id))]}]}}}

    def receive(self, tray=None, *, packet=None, receipt=None, binding=None):
        self.sequence += 1
        receipt = receipt or TaskStreamReceipt(self.binding.session_id, "a" * 64,
                                               self.sequence, self.wall, self.now)
        return self.reports.receive(json.dumps(packet or self.packet(tray)).encode(), receipt,
                                    binding or self.binding)

    def review(self):
        return review_edit(str(uuid.uuid4()), self.reports.snapshot(), self.desired, now=self.now)

    def attempt(self, review=None):
        return EditAttempt(review or self.review(), monotonic=lambda: self.now)

    def claim(self, review):
        # Models the caller's existing durable gate; NOT a production ledger.
        with self.ledger_lock:
            self.claims.append(review)
            if review.job_id in self.claimed:
                return False
            self.claimed.add(review.job_id)
            return True

    def submit(self, attempt, **changes):
        return attempt.submit(self.reports.snapshot(), **{
            "claim_input": self.claim, "input_once": self.inputs.append, **changes})

    def desired_tray(self):
        return dict(self.tray, **vars(self.desired))

    def assert_closed(self):
        with self.assertRaises(FilamentError):
            self.reports.snapshot()

    def test_actual_wire_field_names_do_not_confuse_family_preset_or_spool(self):
        snapshot = self.reports.snapshot()
        self.assertEqual(snapshot.metadata.tray_info_idx, "GFA00")
        self.assertEqual(snapshot.metadata.setting_id, "GFSA00_22")
        self.assertEqual(self.review().spool_identity, "unknown")
        self.assertEqual(snapshot.binding.slot_id, 1)

    def test_binding_rejects_virtual_slots_unknown_serial_and_wrong_ht_slot(self):
        for changed in ({"ams_id": 255}, {"ams_serial_sha256": ""}, {"ams_type": 0},
                        {"ams_type": 4, "ams_id": 128, "slot_id": 1}, {"ams_id": True}):
            with self.subTest(changed=changed), self.assertRaises(FilamentError):
                replace(self.binding, **changed)

    def test_ht_uses_physical_unit_and_slot_not_flat_tray_index(self):
        self.binding = replace(self.binding, ams_type=4, ams_id=130, slot_id=0)
        self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
        self.receive()
        review = self.review()
        self.assertEqual(review.before.binding.presence_bit, 18)
        self.assertEqual((review.before.binding.ams_id, review.before.binding.slot_id), (130, 0))

    def test_missing_fields_stay_missing_not_fabricated_by_defaults(self):
        self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
        self.receive({"id": "1", "tray_color": "218959FF"})
        with self.assertRaisesRegex(FilamentError, "report_incomplete"):
            self.review()
        self.assertIsNone(self.reports.snapshot().field("tag_uid"))

    def test_sparse_reports_retain_original_per_field_receipts(self):
        original = self.reports.snapshot().field("tray_color").receipt
        self.advance(10)
        self.receive({"id": "1", "nozzle_temp_max": "240"})
        snapshot = self.reports.snapshot()
        self.assertEqual(snapshot.field("tray_color").receipt, original)
        self.assertEqual(snapshot.field("nozzle_temp_max").receipt.received_uptime, self.now)
        self.advance(6)
        self.receive(packet={"print": {"command": "push_status", "bed_temper": 20}})
        with self.assertRaisesRegex(FilamentError, "report_stale"):
            self.review()

    def test_command_echo_never_updates_reported_metadata(self):
        before = self.reports.snapshot()
        self.advance()
        echo = {"print": dict(command="ams_filament_setting", ams_id=0, tray_id=1, **vars(self.desired))}
        self.assertFalse(self.receive(packet=echo))
        self.assertEqual(before, self.reports.snapshot())

    def test_status_message_absent_zero_one_are_supported(self):
        for mode in ("absent", 0, 1):
            with self.subTest(mode=mode):
                self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
                packet = self.packet()
                if mode != "absent":
                    packet["print"]["msg"] = mode
                self.assertTrue(self.receive(packet=packet))
                self.assertEqual(self.review().before.metadata.tray_type, "PLA")

    def test_invalid_status_message_type_fails_closed(self):
        for mode in (True, False, 2, -1, "1", None, 1.0):
            with self.subTest(mode=mode):
                self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
                packet = self.packet()
                packet["print"]["msg"] = mode
                with self.assertRaises(FilamentError):
                    self.receive(packet=packet)
                self.assert_closed()

    def test_diff_omitted_array_keys_do_not_refresh_original_slot_fields(self):
        original = self.reports.snapshot().field("tray_color")
        self.advance(10)
        self.receive(packet={"print": {"command": "push_status", "msg": 1,
                                      "ams": {"tray_exist_bits": "2"}}})
        self.assertEqual(self.reports.snapshot().field("tray_color"), original)
        self.advance(6)
        self.receive(packet={"print": {"command": "push_status", "msg": 1,
                                      "ams": {"ams": [{"id": "0", "info": "3"}]}}})
        self.assertEqual(self.reports.snapshot().field("tray_color"), original)
        with self.assertRaisesRegex(FilamentError, "report_stale"):
            self.review()

    def test_diff_included_arrays_replace_members_instead_of_borrowing_base(self):
        arrays = ([], [{"id": "1", "info": "3", "tray": [self.tray]}],
                  [{"id": "0", "info": "3", "tray": [dict(self.tray, id="0")]}])
        for units in arrays:
            with self.subTest(units=units):
                self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
                self.receive()
                self.advance()
                with self.assertRaises(FilamentError):
                    self.receive(packet={"print": {"command": "push_status", "msg": 1,
                                                  "ams": {"ams": units}}})
                self.assert_closed()

    def test_other_slots_never_overwrite_target_or_refresh_target_values(self):
        before = self.reports.snapshot()
        self.advance()
        packet = self.packet({"id": "1"})
        packet["print"]["ams"]["ams"][0]["tray"].append(dict(self.desired_tray(), id="0"))
        self.receive(packet=packet)
        self.assertEqual(self.reports.snapshot().metadata, before.metadata)
        self.assertEqual(self.reports.snapshot().field("tray_color").receipt, before.field("tray_color").receipt)

    def test_absent_target_or_duplicate_slot_invalidates_stream(self):
        for trays in ([], [dict(self.tray, id="0")], [self.tray, self.tray]):
            with self.subTest(trays=trays):
                self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
                packet = self.packet()
                packet["print"]["ams"]["ams"][0]["tray"] = trays
                with self.assertRaises(FilamentError):
                    self.receive(packet=packet)
                self.assert_closed()

    def test_printer_session_unit_selection_or_type_change_rejects(self):
        cases = [{"printer_id": "another"}, {"session_id": str(uuid.uuid4())},
                 {"printer_serial_sha256": "c" * 64}, {"ams_serial_sha256": "d" * 64},
                 {"unit_generation": 4}, {"selection_generation": 3}]
        for change in cases:
            with self.subTest(change=change):
                self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
                with self.assertRaises(FilamentError):
                    self.receive(binding=replace(self.binding, **change))
                self.assert_closed()
        self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
        packet = self.packet()
        packet["print"]["ams"]["ams"][0]["info"] = "4"
        with self.assertRaises(FilamentError):
            self.receive(packet=packet)
        self.assert_closed()

    def test_rfid_metadata_is_read_only_and_zero_uid_is_only_unknown(self):
        self.advance()
        self.receive(dict(self.tray, tag_uid="0123456789ABCDEF"))
        with self.assertRaisesRegex(FilamentError, "rfid_read_only"):
            self.review()
        self.advance()
        self.receive(dict(self.tray, tag_uid=""))
        self.assertEqual(self.review().spool_identity, "unknown")

    def test_unloaded_slot_cannot_be_reviewed(self):
        packet = self.packet()
        packet["print"]["ams"]["tray_exist_bits"] = "0"
        self.advance()
        self.receive(packet=packet)
        with self.assertRaisesRegex(FilamentError, "slot_empty"):
            self.review()

    def test_multicolor_scope_is_explicitly_unsupported(self):
        self.advance()
        self.receive(dict(self.tray, cols=["218959FF", "FFFFFFFF"], ctype=0))
        with self.assertRaisesRegex(FilamentError, "multicolor_unsupported"):
            self.review()

    def test_malformed_oversized_duplicate_json_or_numeric_reports_fail_closed(self):
        payloads = [b"{", b" " * (MAX_REPORT_BYTES + 1),
                    b'{"print":{},"print":{"command":"push_status"}}',
                    json.dumps(self.packet(dict(self.tray, nozzle_temp_min=True))).encode(),
                    json.dumps(self.packet(dict(self.tray, tray_color="notrgba"))).encode()]
        for payload in payloads:
            with self.subTest(length=len(payload)):
                self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
                receipt = TaskStreamReceipt(self.binding.session_id, "a" * 64, 1, self.wall, self.now)
                with self.assertRaises(FilamentError):
                    self.reports.receive(payload, receipt, self.binding)
                self.assert_closed()

    def test_reused_reordered_stale_future_receipt_fails_closed(self):
        good = self.reports.snapshot().last_receipt
        for receipt in (good, replace(good, sequence=0),
                        replace(good, sequence=2, received_uptime=self.now - 1),
                        replace(good, sequence=2, received_at=self.wall - MAX_AGE - 1,
                                received_uptime=self.now - MAX_AGE - 1),
                        replace(good, sequence=2, received_at=self.wall + 1, received_uptime=self.now + 1)):
            with self.subTest(receipt=receipt):
                self.reports = SlotReports(self.binding, monotonic=lambda: self.now, wall=lambda: self.wall)
                self.reports.receive(json.dumps(self.packet()).encode(), good, self.binding)
                with self.assertRaises(FilamentError):
                    self.receive(receipt=receipt)
                self.assert_closed()

    def test_metadata_invalid_values_and_unchanged_review_rejected(self):
        for changes in ({"tray_color": "123"}, {"tray_type": "PLA\n"}, {"nozzle_temp_min": 300},
                        {"nozzle_temp_max": 501}, {"nozzle_temp_min": True}):
            with self.subTest(changes=changes), self.assertRaises(FilamentError):
                replace(self.desired, **changes)
        with self.assertRaisesRegex(FilamentError, "unchanged"):
            review_edit(str(uuid.uuid4()), self.reports.snapshot(), self.reports.snapshot().metadata, now=self.now)

    def test_review_is_immutable_and_does_not_modify_project_or_received_packet(self):
        project = {"filaments": ["Exact project PLA"], "routing": [1, 0], "draft": "untouched"}
        project_before = json.dumps(project)
        packet_before = json.dumps(self.packet())
        review = self.review()
        with self.assertRaises(FrozenInstanceError):
            review.desired.tray_type = "ABS"
        self.assertEqual(json.dumps(project), project_before)
        self.assertEqual(json.dumps(self.packet()), packet_before)
        self.assertEqual(review.before.metadata.tray_type, "PLA")

    def test_equal_fresh_report_can_revalidate_but_changed_then_restored_cannot(self):
        attempt = self.attempt()
        self.advance()
        self.receive()
        self.assertEqual(self.submit(attempt), "awaiting_report")
        other = self.attempt()
        self.advance()
        self.receive(dict(self.tray, tray_color="FFFFFFFF"))
        self.advance()
        self.receive()
        self.assertEqual(self.submit(other), "rejected_before_input")
        self.assertEqual(len(self.inputs), 1)

    def test_new_identical_report_cannot_extend_original_review_freshness(self):
        attempt = self.attempt()
        original = attempt.review.before
        self.advance(61)
        packet = self.packet()
        packet["print"]["msg"] = 1
        self.receive(packet=packet)
        current = self.reports.snapshot()
        self.assertEqual(current.revision, original.revision)
        self.assertEqual(current.metadata, original.metadata)
        self.assertEqual(current.field("tray_color").receipt.received_uptime, self.now)
        self.assertEqual(self.submit(attempt), "rejected_before_input")
        self.assertEqual(self.claims, [])
        self.assertEqual(self.inputs, [])
        # A separately reviewed current snapshot is permitted, not an extension
        # of the old, unconsumed user's review.
        self.assertEqual(self.submit(self.attempt()), "awaiting_report")

    def test_claim_latency_cannot_extend_original_review_with_newer_current_fields(self):
        attempt = self.attempt()
        self.advance(14)
        self.receive()
        def slow_claim(review):
            self.advance(2)
            return self.claim(review)
        self.assertEqual(self.submit(attempt, claim_input=slow_claim), "rejected_before_input")
        self.assertEqual(len(self.claims), 1)
        self.assertEqual(self.inputs, [])

    def test_cancel_before_input_and_after_durable_claim_do_not_invoke(self):
        first = self.attempt()
        self.assertEqual(self.submit(first, cancelled=lambda: True), "cancelled_before_input")
        self.assertEqual(self.claims, [])
        second = self.attempt()
        self.assertEqual(self.submit(second, cancelled=lambda: second.review.job_id in self.claimed), "cancelled_before_input")
        self.assertEqual(self.inputs, [])
        self.assertEqual(self.submit(self.attempt(second.review)), "rejected_before_input")

    def test_failed_claim_never_invokes_and_same_attempt_cannot_retry(self):
        attempt = self.attempt()
        self.assertEqual(self.submit(attempt, claim_input=lambda _: False), "rejected_before_input")
        with self.assertRaisesRegex(FilamentError, "no_replay"):
            self.submit(attempt)
        self.assertEqual(self.inputs, [])

    def test_claim_delay_cannot_make_stale_evidence_current(self):
        def slow_claim(review):
            self.advance(MAX_AGE + 1)
            return self.claim(review)
        attempt = self.attempt()
        self.assertEqual(self.submit(attempt, claim_input=slow_claim), "rejected_before_input")
        self.assertEqual(self.inputs, [])

    def test_existing_durable_gate_prevents_replay_across_attempt_instances(self):
        review = self.review()
        attempts = [self.attempt(review), self.attempt(review)]
        threads = [threading.Thread(target=self.submit, args=(a,)) for a in attempts]
        for thread in threads: thread.start()
        for thread in threads: thread.join()
        self.assertEqual(len(self.inputs), 1)
        self.assertCountEqual([a.state for a in attempts], ["awaiting_report", "rejected_before_input"])
        self.assertEqual(self.inputs[0], review)

    def test_possible_input_exception_and_timeout_are_unknown_and_never_retried(self):
        def lost_reply(review):
            self.inputs.append(review)
            raise TimeoutError("synthetic lost acknowledgement")
        attempt = self.attempt()
        self.assertEqual(self.submit(attempt, input_once=lost_reply), "unknown_after_input")
        self.assertEqual(self.submit(self.attempt(attempt.review)), "rejected_before_input")
        self.assertEqual(len(self.inputs), 1)
        waiting = self.attempt()
        self.submit(waiting)
        self.assertEqual(waiting.finish_waiting(), "unknown_after_input")

    def test_only_complete_new_printer_report_confirms_metadata(self):
        attempt = self.attempt()
        self.submit(attempt)
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        self.advance()
        self.receive(self.desired_tray())
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "metadata_reported")
        with self.assertRaisesRegex(FilamentError, "no_replay"):
            self.submit(attempt)

    def test_partial_matching_report_does_not_make_old_equal_fields_new(self):
        self.desired = replace(self.reports.snapshot().metadata, tray_color="FFFFFFFF")
        attempt = self.attempt()
        self.submit(attempt)
        self.advance()
        self.receive({"id": "1", "tray_color": "FFFFFFFF"})
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        self.advance()
        self.receive(self.desired_tray())
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "metadata_reported")

    def test_delayed_old_receipt_wrong_spool_or_new_session_cannot_confirm(self):
        attempt = self.attempt()
        self.submit(attempt)
        self.receive(self.desired_tray())  # Equal receive time is not after input.
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        self.advance()
        self.receive(dict(self.desired_tray(), tray_uuid="unexpected-uid"))
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        self.advance()
        self.receive(self.desired_tray())
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        changed = replace(self.reports.snapshot(), binding=replace(self.binding, session_id=str(uuid.uuid4())))
        self.assertEqual(attempt.reconcile(changed), "unknown_after_input")

    def test_observed_removal_after_input_cannot_be_erased_by_reinsertion(self):
        attempt = self.attempt()
        self.submit(attempt)
        self.advance()
        packet = self.packet(self.desired_tray())
        packet["print"]["ams"]["tray_exist_bits"] = "0"
        self.receive(packet=packet)
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        self.advance()
        self.receive(self.desired_tray())
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")

    def test_single_color_companion_fields_must_also_be_fresh_and_consistent(self):
        self.advance()
        self.receive(dict(self.tray, cols=[self.tray["tray_color"]], ctype=2))
        attempt = self.attempt()
        self.submit(attempt)
        self.advance()
        self.receive(self.desired_tray())
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        self.advance()
        self.receive(dict(self.desired_tray(), cols=[self.tray["tray_color"]], ctype=2))
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "unknown_after_input")
        self.advance()
        self.receive(dict(self.desired_tray(), cols=[self.desired.tray_color], ctype=2))
        self.assertEqual(attempt.reconcile(self.reports.snapshot()), "metadata_reported")

    def test_disconnect_is_terminal_and_old_review_not_rearmed(self):
        self.reports.close()
        self.assert_closed()
        with self.assertRaises(FilamentError):
            self.receive()


if __name__ == "__main__":
    unittest.main()
