"""Drive the real Companion window with a synthetic host, vault and worker queue."""
import gc
import time
import tkinter as tk
import unittest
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

    def test_first_launch_and_code_retry_keep_rate_limit_and_focus(self):
        w = self.launch()
        self.assertEqual(w.page, "welcome")
        self.host.start.assert_not_called()
        ipad = w.device_rows["ipad"][1].winfo_children()[0]
        iphone = w.device_rows["iphone"][1].winfo_children()[0]
        self.assertIs(self.root.focus_lastfor(), ipad)
        iphone.invoke()
        self.assertIn("Printer → Set up or Connection", w.description["text"])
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
