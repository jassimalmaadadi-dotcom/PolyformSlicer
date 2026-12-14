"""Drive the real Companion window with a synthetic host, vault and worker queue."""
import gc
import hashlib
import time
import tkinter as tk
import unittest
import uuid
from unittest.mock import Mock, patch

from controller.windows import app


PRINTER = {"name": "Workshop", "host": "192.168.1.2", "serial": "ABC123456789"}


class CompanionJourneyTests(unittest.TestCase):
    def setUp(self):
        try:
            self.root = tk.Tk()
        except tk.TclError as error:
            self.skipTest(f"Tk display unavailable: {error}")
        self.addCleanup(self.dispose)
        self.root.withdraw()
        self.enterContext(patch.object(app, "Pake"))
        self.host = self.enterContext(patch.object(app, "Host")).return_value
        self.host.identity = None
        self.host.saved_device_classes.return_value = set()
        self.enterContext(patch.object(app.Path, "read_text", return_value="relay.example.test"))
        self.enterContext(patch.object(app, "startup", return_value=False))
        self.enterContext(patch.object(app.CompanionWindow, "apply_awake"))
        self.thread = self.enterContext(patch.object(app.threading, "Thread"))
        self.vault = Mock()
        self.vault.read.return_value = {}

    def dispose(self):
        for token in self.root.tk.call("after", "info"):
            self.root.after_cancel(token)
        self.root.destroy()
        self.window = self.root = self.host = self.thread = None
        gc.collect()

    def launch(self, *, saved=False, paused=False):
        if saved:
            self.host.identity = {"printer": dict(PRINTER, access_code="test-only"), "mobile_setup_count": 1}
            self.host.saved_device_classes.return_value = {"ipad"}
            self.vault.read.return_value = {"paused": paused, "awake": True}
        self.window = app.CompanionWindow(self.root, self.vault)
        self.root.deiconify()
        self.root.update()
        return self.window

    def test_automatic_updates_are_optional_and_manual_check_stays_available(self):
        feed = Mock()
        feed.automatic.return_value = True
        with patch.object(app.updater, "installed_feed", return_value=feed):
            w = self.launch(saved=True)
            self.assertTrue(w.automatic.get())
            self.assertIn(w.release, w.update_note.get())
            w.automatic.set(False)
            w.set_automatic()
            feed.set_automatic.assert_called_once_with(False)
            w.periodic_updates()
            self.thread.assert_not_called()
            w.update_button.invoke()
            self.assertTrue(w.update_checking)
            self.assertEqual(self.thread.call_count, 1)
            w.event("update_check", (True, "current", None))
            self.assertIn("up to date", w.update_note.get())
            self.assertFalse(w.automatic.get())
            with patch.object(app.messagebox, "askyesno", return_value=False):
                w.event("update_check", (True, "ready", {"new": {"release": {"version": "test"}}}))
            self.assertIsNone(w.offer)
            self.host.stop.assert_not_called()
            self.vault.write.assert_not_called()

    def test_disabled_updates_cancel_pending_activation_and_manual_setup_never_restarts(self):
        feed = Mock()
        feed.automatic.return_value = True
        with patch.object(app.updater, "installed_feed", return_value=feed):
            w = self.launch(saved=True)
            w.event("update_check", (False, "ready", {"manual": False}))
            w.start_pairing("iPhone")
            with patch.object(app, "reserve_restart") as reserve:
                w.try_update()
                reserve.assert_not_called()
            w.automatic.set(False)
            w.set_automatic()
            self.assertIsNone(w.offer)
            self.host.stop.assert_not_called()

    def test_portable_install_explains_setup_without_launching_the_feed(self):
        w = self.launch()
        w.update_button.invoke()
        self.assertIn("Setup installer", w.status.get())
        self.assertFalse(w.automatic.get())
        self.thread.assert_not_called()

    def test_slow_host_stop_restarts_after_join_without_overriding_pause(self):
        w = self.launch(saved=True)
        prior = self.host.thread
        prior.is_alive.return_value = True
        self.host.cancel.is_set.return_value = True
        self.host.start.reset_mock()
        with patch.object(w.root, "after") as schedule:
            w.resume_after_update(prior)
            self.host.start.assert_not_called()
            schedule.assert_called_once_with(500, w.resume_after_update, prior)
            prior.is_alive.return_value = False
            w.resume_after_update(prior)
            self.host.start.assert_called_once()
            w.settings["paused"] = True
            w.resume_after_update(prior)
            self.host.start.assert_called_once()

    def test_first_launch_and_code_retry_keep_rate_limit_and_focus(self):
        w = self.launch()
        self.assertEqual(w.page, "welcome")
        self.host.start.assert_not_called()
        ipad = w.device_rows["ipad"][1].winfo_children()[0]
        iphone = w.device_rows["iphone"][1].winfo_children()[0]
        self.assertIs(self.root.focus_lastfor(), ipad)
        iphone.invoke()
        self.assertIn("Printer → Add printer or Connection", w.description["text"])
        w.event("code", ("000000", time.monotonic() - 1))
        w.update_timer()
        self.assertNotIn("0", w.code.get())
        self.assertTrue(w.new_code.instate(["disabled"]))
        w.event("failure", "code_used")
        w.event("closed", None)
        self.assertIn("available in", w.expiry.get())
        w.new_code.invoke()
        self.assertEqual(self.thread.call_count, 1)
        w.cooldown_until = time.monotonic() - 1
        w.update_timer()
        self.assertFalse(w.new_code.instate(["disabled"]))
        w.new_code.invoke()
        self.assertEqual(self.thread.call_count, 2)
        w.event("code", ("000000", time.monotonic() + 20))
        w.cancel_pairing()
        self.assertEqual(w.page, "welcome")
        self.assertFalse(w.code.get())
        self.vault.write.assert_not_called()

    def test_empty_scan_and_bad_fields_keep_input_and_focus_the_first_error(self):
        w = self.launch()
        w.show_discovery()
        self.assertTrue(w.rescan.instate(["disabled"]))
        w.event("discovered", [])
        self.assertIn("Windows Firewall", w.discovery_message.get())
        self.assertTrue(w.devices.instate(["disabled"]))
        self.assertFalse(w.rescan.instate(["disabled"]))
        for field, message, value in (("name", "printer name", "Workshop"),
                                      ("host", "IPv4", "192.168.1.2"),
                                      ("serial", "serial number", "abc123456789"),
                                      ("access_code", "LAN access code", "test-only")):
            w.connect.invoke()
            self.root.update()
            self.assertIn(message, w.status.get())
            self.assertIs(self.root.focus_lastfor(), w.fields[field])
            w.fields[field].insert(0, value)
        w.connect.invoke()
        self.assertEqual(w.fields["access_code"].get(), "")
        self.assertTrue(w.back.instate(["disabled"]))
        self.assertTrue(w.connect.instate(["disabled"]))
        w.event("failure", "printer_refused")
        w.event("closed", None)
        self.assertIs(self.root.focus_lastfor(), w.fields["access_code"])
        self.assertIn("access code", w.status.get())
        self.assertEqual(w.fields["name"].get(), "Workshop")
        self.assertFalse(w.connect.instate(["disabled"]))

    def test_change_printer_prefills_public_fields_only_and_cancel_preserves_saved_selection(self):
        w = self.launch(saved=True, paused=True)
        self.host.start.assert_not_called()
        self.assertTrue(w.awake.get())
        self.assertEqual(w.relay_status.get(), "Stopped")
        self.assertEqual(w.device_rows["ipad"][0]["text"], "Paired · Offline")
        self.assertIs(self.root.focus_lastfor(), w.run_button)
        w.show_discovery()
        self.assertEqual(w.fields["host"].get(), PRINTER["host"])
        self.assertEqual(w.fields["access_code"].get(), "")
        w.event("discovered", [dict(PRINTER, serial="DEF123456789")])
        w.fields["access_code"].insert(0, "test-only")
        w.devices.current(0)
        w.select_printer(None)
        self.assertFalse(w.fields["access_code"].get())
        w.fields["access_code"].insert(0, "test-only")
        with patch.object(app.messagebox, "askyesno", return_value=False) as prompt:
            w.connect.invoke()
            self.assertEqual(prompt.call_args.kwargs["default"], app.messagebox.NO)
        w.back.invoke()
        self.assertEqual(self.host.identity["printer"]["serial"], PRINTER["serial"])
        self.assertEqual(w.paired_devices, {"ipad"})
        self.vault.write.assert_not_called()

    def test_scan_error_can_retry_without_overwriting_manual_input(self):
        w = self.launch()
        w.show_discovery()
        with patch.object(app.printer, "discover", side_effect=PermissionError):
            self.thread.call_args.kwargs["target"]()
        w.event(*w.events.get_nowait())
        self.assertIn("permissions", w.discovery_message.get())
        self.assertFalse(w.rescan.instate(["disabled"]))
        w.fields["name"].insert(0, "Manual entry")
        w.rescan.invoke()
        w.event("discovered", [PRINTER])
        self.assertEqual(w.fields["name"].get(), "Manual entry")
        self.assertFalse(w.devices.instate(["disabled"]))
        self.assertEqual(w.devices.current(), -1)
        w.devices.current(0)
        w.select_printer(None)
        self.assertEqual(w.fields["name"].get(), PRINTER["name"])
        self.assertEqual(w.fields["access_code"].get(), "")

    def test_recovery_action_and_fleet_visible_without_settings(self):
        w = self.launch(saved=True)
        self.host.start.assert_called_once()
        self.assertEqual(w.relay_status.get(), "Starting…")
        w.event("lan", False)
        w.event("running", True)
        self.assertIn("Windows Firewall", w.description["text"])
        w.event("lan", True)
        w.event("relay", False)
        self.assertIn("internet", w.description["text"])
        w.event("stale_route", True)
        self.assertFalse(w.details_expanded.get())
        self.assertEqual(w.pair_another["text"], "Pair again")
        self.assertIs(w.pairing_actions.pack_info()["in"], w.main_pairing_actions)
        self.assertEqual(w.printer_rows.master.winfo_manager(), "pack")
        self.assertIs(w.printer_rows.master.master, w.card)
        self.assertIs(w.relay_label.master.master, w.card)
        w.pair_another.invoke()
        w.cancel_pairing()
        self.assertEqual(w.relay_status.get(), "Pair again")
        w.event("closed", None)
        w.event("relay", True)
        self.assertEqual(w.relay_status.get(), "Ready")
        self.assertIn("reconnect", w.description["text"])
        self.assertEqual(w.device_rows["ipad"][0]["text"], "Paired · Offline")
        w.event("printer", False)
        self.assertIn("LAN access code", w.description["text"])
        w.event("printer_fleet", {"printers": [dict(PRINTER, id="A", state="offline")], "devices": []})
        self.assertIn("Printer offline", w.description["text"])
        self.assertEqual(w.printer_rows.item("A", "values")[1], "Offline")
        w.event("running", False)
        self.assertEqual(w.printer_rows.item("A", "values")[1], "No recent update")
        self.assertEqual(w.relay_status.get(), "Stopped")

    def test_small_window_keeps_retry_and_settings_reachable(self):
        w = self.launch(saved=True, paused=True)
        self.root.geometry("620x390")
        self.root.deiconify()
        self.root.update()
        w.event("printer_fleet", {"printers": [dict(PRINTER, id=str(i), state="idle") for i in range(7)],
                                  "devices": []})
        w.details_button.invoke()
        self.root.update()
        self.assertLess(w.viewport.yview()[0], 1)
        self.assertGreater(w.viewport.yview()[0], 0)
        self.assertAlmostEqual(w.viewport.yview()[1], 1, places=2)
        self.assertLessEqual(w.run_button.winfo_rooty() + w.run_button.winfo_height(),
                             self.root.winfo_rooty() + self.root.winfo_height())
        w.run_button.invoke()
        self.assertTrue(w.run_button.instate(["disabled"]))
        w.event("failure", "host_start_failed")
        self.assertIn("9443", w.status.get())
        self.assertFalse(w.run_button.instate(["disabled"]))

    def test_host_failure_survives_the_shutdown_notification(self):
        w = self.launch(saved=True)
        w.event("running", True)
        w.event("failure", "host_start_failed")
        w.event("running", False)
        self.assertIn("9443", w.status.get())
        self.assertEqual(w.relay_status.get(), "Stopped")
        self.assertFalse(w.run_button.instate(["disabled"]))

    def test_restricted_login_settings_do_not_hide_saved_pairings(self):
        app.startup.side_effect = PermissionError
        w = self.launch(saved=True, paused=True)
        self.assertFalse(w.startup_available)
        self.assertEqual(w.device_rows["ipad"][0]["text"], "Paired · Offline")
        self.host.start.assert_not_called()
        self.vault.write.assert_not_called()
        app.startup.assert_called_once_with()

    def test_denied_login_change_restores_previous_choice(self):
        w = self.launch(saved=True, paused=True)
        self.assertFalse(w.autostart.get())
        app.startup.side_effect = PermissionError
        w.autostart.set(True)
        w.set_startup()
        self.assertFalse(w.autostart.get())
        self.assertIn("Startup", w.status.get())
        self.vault.write.assert_not_called()

    def open_additional(self):
        w = self.launch(saved=True)
        w.event("running", True)
        target = dict(name="Desk", host="192.168.1.42", serial="ABC123456780")
        row = dict(id=hashlib.sha256(target["serial"].encode()).hexdigest(), name=target["name"],
                   host=target["host"], primary=False, state="idle", print_files_enabled=False)
        w.event("printer_fleet", {"printers": [row], "devices": []})
        w.add_printer.invoke()
        self.assertEqual(w.page, "discovery")
        self.assertEqual(w.fields["host"].get(), target["host"])
        self.assertEqual(w.fields["name"].get(), target["name"])
        self.assertFalse(w.fields["access_code"].get())
        self.root.update()
        w.event("discovered", [PRINTER, target])
        self.root.update()
        self.assertEqual(w.fields["serial"].get(), target["serial"])
        self.assertIs(self.root.focus_lastfor(), w.fields["access_code"])
        return w, target

    def drain_work(self):
        self.thread.call_args.kwargs["target"]()
        while not self.window.events.empty():
            self.window.event(*self.window.events.get_nowait())

    def test_enable_print_files_uses_only_the_selected_secondary_and_keeps_existing_data(self):
        w, target = self.open_additional()
        primary = dict(self.host.identity["printer"])
        w.fields["access_code"].insert(0, "testonly")
        w.connect.invoke()
        self.assertFalse(w.fields["access_code"].get())
        self.assertTrue(w.back.instate(["disabled"]))
        self.drain_work()
        self.assertEqual(w.page, "ready")
        self.assertIn("Printing and files enabled", w.status.get())
        self.host.enable_print_files.assert_called_once()
        self.assertEqual(self.host.enable_print_files.call_args.args[0], dict(target, access_code="testonly"))
        self.assertEqual(self.host.identity["printer"], primary)
        self.assertEqual(w.paired_devices, {"ipad"})
        self.host.configure.assert_not_called()
        self.host.stop.assert_not_called()
        self.host.restart.assert_not_called()
        self.vault.write.assert_not_called()

    def test_enable_refuses_changed_serial_or_missing_fleet_and_never_falls_back_to_main(self):
        w, target = self.open_additional()
        w.fields["serial"].delete(0, tk.END)
        w.fields["serial"].insert(0, PRINTER["serial"])
        w.fields["access_code"].insert(0, "testonly")
        w.connect.invoke()
        self.assertIn("printer changed", w.status.get())
        self.assertEqual(self.thread.call_count, 1)  # discovery only
        w.fields["serial"].delete(0, tk.END)
        w.fields["serial"].insert(0, target["serial"])
        w.event("printer_fleet", None)
        w.connect.invoke()
        self.assertEqual(self.thread.call_count, 1)
        w.back.invoke()
        self.assertEqual(w.page, "ready")
        self.host.enable_print_files.assert_not_called()
        self.host.configure.assert_not_called()

    def test_rejected_secondary_code_can_retry_and_never_switches_main(self):
        w, target = self.open_additional()
        self.host.enable_print_files.side_effect = app.PairingError("printer_refused")
        w.fields["access_code"].insert(0, "testonly")
        w.connect.invoke()
        self.drain_work()
        self.assertIn("access code", w.status.get())
        self.assertFalse(w.fields["access_code"].get())
        self.assertEqual(w.fields["host"].get(), target["host"])
        self.assertEqual(w.fields["host"]["state"], "readonly")
        self.assertIs(self.root.focus_lastfor(), w.fields["access_code"])
        self.host.configure.assert_not_called()
        self.vault.write.assert_not_called()

    def test_health_check_is_read_only_and_does_not_claim_remote_printer_or_device(self):
        w = self.launch(saved=True)
        w.event("running", True)
        self.host.controller_healthy.return_value = True
        w.check_button.invoke()
        self.assertTrue(w.check_button.instate(["disabled"]))
        self.drain_work()
        self.assertFalse(w.check_button.instate(["disabled"]))
        self.assertIn("No current main printer report", w.status.get())
        self.assertIn("away service unavailable", w.status.get())
        self.assertEqual(w.device_rows["ipad"][0]["text"], "Paired · Offline")
        self.assertEqual(w.device_rows["iphone"][0]["text"], "Not paired")
        self.host.controller_healthy.side_effect = TimeoutError()
        w.check_button.invoke()
        self.drain_work()
        self.assertIn("isn’t responding", w.status.get())
        self.host.configure.assert_not_called()
        self.host.restart.assert_not_called()
        self.vault.write.assert_not_called()

    def test_revoke_after_mobile_removal_selects_exact_desktop_record_and_keeps_main(self):
        w = self.launch(saved=True, paused=True)
        self.host.print_file_members.return_value = [
            dict(id="a" * 64, host="192.168.1.5", name="Workshop"),
            dict(id="b" * 64, host="192.168.1.6", name="Workshop")]
        w.details_button.invoke()
        w.disable_printer.invoke()
        self.drain_work()
        self.assertEqual(w.page, "disable")
        self.assertEqual(len(w.saved_printers["values"]), 2)
        w.saved_printers.current(1)
        with patch.object(app.messagebox, "askyesno", return_value=False) as prompt:
            w.disable_button.invoke()
            self.assertEqual(prompt.call_args.kwargs["default"], app.messagebox.NO)
            self.assertIn("192.168.1.6", prompt.call_args.args[1])
        self.host.disable_print_files.assert_not_called()
        with patch.object(app.messagebox, "askyesno", return_value=True):
            w.disable_button.invoke()
        self.drain_work()
        self.host.disable_print_files.assert_called_once_with("b" * 64, "192.168.1.6")
        self.assertEqual(w.page, "ready")
        self.assertIn("disabled", w.status.get())
        self.assertEqual(w.paired_devices, {"ipad"})
        self.assertTrue(w.settings["paused"])
        self.host.start.assert_not_called()
        self.host.revoke_devices.assert_not_called()
        self.host.configure.assert_not_called()
        self.vault.write.assert_not_called()

    def test_delayed_desktop_list_cannot_replace_a_new_revocation_selection(self):
        w = self.launch(saved=True, paused=True)
        w.show_disable_printing()
        older = self.thread.call_args.kwargs["target"]
        w.back.invoke()
        w.show_disable_printing()
        self.host.print_file_members.return_value = [dict(id="f" * 64, host="192.168.1.55", name="Orphan")]
        older()
        w.event(*w.events.get_nowait())
        self.assertTrue(w.disable_button.instate(["disabled"]))
        self.assertEqual(w.enrolled, [])
        self.host.disable_print_files.assert_not_called()

    def review_item(self, *, kind="print", state="uncertain"):
        return dict(kind=kind, state=state, printer_id="e" * 64, printer_name="Desk", printer_host="192.168.1.42",
                    operation_id=str(uuid.uuid4()), challenge=str(uuid.uuid4()))

    def test_detached_warning_requires_an_explicit_check_and_does_not_repeat_an_operation(self):
        w = self.launch(saved=True)
        w.event("running", True)
        self.assertFalse(w.review_actions.winfo_manager())
        w.event("print_file_recoveries", [self.review_item(state="printing"), self.review_item(kind="storage", state="running")])
        self.assertFalse(w.review_actions.winfo_manager())
        first, second = self.review_item(), self.review_item(kind="storage")
        w.event("print_file_recoveries", [first, second])
        self.assertTrue(w.review_actions.winfo_manager())
        w.review_activity.invoke()
        self.assertEqual(w.page, "review")
        w.review_list.current(1)
        with patch.object(app.messagebox, "askyesno", return_value=False) as prompt:
            w.confirm_review.invoke()
            self.assertEqual(prompt.call_args.kwargs["default"], app.messagebox.NO)
            self.assertIn(second["operation_id"][:8], prompt.call_args.args[1])
        self.host.resolve_print_file_operation.assert_not_called()
        self.host.resolve_print_file_operation.return_value = True
        with patch.object(app.messagebox, "askyesno", return_value=True):
            w.confirm_review.invoke()
        self.assertTrue(w.back.instate(["disabled"]))
        self.drain_work()
        self.assertIn("Warning cleared", w.status.get())
        self.assertEqual(w.recoveries, (first,))
        self.host.resolve_print_file_operation.assert_called_once_with(second)
        self.host.configure.assert_not_called()
        self.host.enable_print_files.assert_not_called()
        self.host.revoke_devices.assert_not_called()
        self.vault.write.assert_not_called()

    def test_stale_or_rejected_operation_cannot_claim_resolution(self):
        w = self.launch(saved=True)
        w.event("running", True)
        earlier = self.review_item()
        w.event("print_file_recoveries", [earlier])
        w.review_activity.invoke()
        w.event("print_file_recoveries", [dict(earlier, challenge=str(uuid.uuid4()))])
        self.assertTrue(w.confirm_review.instate(["disabled"]))
        w.confirm_review.invoke()
        self.host.resolve_print_file_operation.assert_not_called()
        w.back.invoke()
        w.review_activity.invoke()
        self.host.resolve_print_file_operation.side_effect = app.PairingError("printer_recovery_required")
        with patch.object(app.messagebox, "askyesno", return_value=True):
            w.confirm_review.invoke()
        self.drain_work()
        self.assertIn("Couldn’t confirm", w.status.get())
        self.assertEqual(self.host.resolve_print_file_operation.call_count, 1)
        w.event("print_file_recoveries", [])
        self.assertFalse(w.review_actions.winfo_manager())
