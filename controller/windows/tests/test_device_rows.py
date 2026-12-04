"""Exercise the Companion's real Tk device rows with an isolated window and no printer."""
import gc
import tkinter as tk
import unittest
from types import SimpleNamespace
from unittest.mock import Mock

from controller.windows.app import CompanionWindow


class CompanionDeviceRowsTests(unittest.TestCase):
    def setUp(self):
        try:
            root = tk.Tk()
        except tk.TclError as error:
            self.skipTest(f"Tk display unavailable: {error}")
        window = self.window = CompanionWindow.__new__(CompanionWindow)
        window.root = root
        self.addCleanup(self.dispose_dashboard)
        root.withdraw()
        window.main = tk.Frame(root)
        window.main.pack()
        window.running = True
        window.printer = window.relay = False
        window.status = tk.StringVar(root)
        window.autostart = tk.BooleanVar(root)
        window.awake = tk.BooleanVar(root)
        window.details_expanded = tk.BooleanVar(root, value=False)
        window.code = tk.StringVar(root)
        window.expiry = tk.StringVar(root)
        window.host = SimpleNamespace(identity={"printer": {"name": "Test printer"}})
        window.invitation = None
        window.mobile_connections = {}
        window.printer_fleet = {}
        window.apply_awake = Mock()
        window.start_pairing = Mock(side_effect=window.show_pairing)

    def dispose_dashboard(self):
        window = self.window
        window.root.destroy()
        # The mock holds a bound window method. Break that cycle and release
        # Tk objects here, before subsequent tests start worker threads.
        if hasattr(window, "start_pairing") and isinstance(window.start_pairing, Mock):
            window.start_pairing.side_effect = None
        self.window = None
        del window
        gc.collect()

    def assert_row(self, kind, connected):
        status, actions = self.window.device_rows[kind]
        self.assertEqual(str(status.cget("text")), "Connected" if connected else "Not connected")
        self.assertEqual(actions.winfo_manager(), "" if connected else "grid")
        return actions.winfo_children()[0]

    def test_either_disconnected_device_can_pair_and_cancel_without_changing_the_other(self):
        window = self.window
        window.show_ready()
        for offline, online in (("iphone", "ipad"), ("ipad", "iphone")):
            window.event("mobile_connections", {online: {"state": "connected"}, offline: {"state": "not_connected"}})
            self.assert_row(online, True)
            button = self.assert_row(offline, False)
            device = {"iphone": "iPhone", "ipad": "iPad"}[offline]
            self.assertEqual(str(button.cget("text")), f"Pair {device}")
            button.invoke()
            window.start_pairing.assert_called_with(device)
            self.assertEqual(window.page, "pair")
            labels = [str(label.cget("text")) for label in window.main.winfo_children()
                      if isinstance(label, tk.Label)]
            self.assertIn(f"Pair {device}", labels)
            path = "Settings → Connection" if device == "iPad" else "Printer → Set up or Connection"
            self.assertTrue(any(f"On your {device}, open {path}" in text for text in labels))
            window.cancel_pairing()
            self.assertEqual(window.page, "ready")
            self.assert_row(online, True)
            self.assert_row(offline, False)

    def test_fresh_setup_and_expiry_offer_the_correct_pair_actions(self):
        window = self.window
        window.host.identity = None
        window.running = False
        window.show_welcome()
        self.assertEqual(str(self.assert_row("ipad", False).cget("text")), "Pair iPad")
        self.assertEqual(str(self.assert_row("iphone", False).cget("text")), "Pair iPhone")
        window.host.identity = {"printer": {"name": "Test printer"}}
        window.running = True
        window.show_ready()
        window.event("mobile_connections", {"ipad": {"state": "connected"}, "iphone": {"state": "connected"}})
        self.assert_row("ipad", True)
        self.assert_row("iphone", True)
        window.event("mobile_connections", {"ipad": {"state": "not_connected"}, "iphone": {"state": "connected"}})
        self.assert_row("ipad", False)
        self.assert_row("iphone", True)

    def test_printers_keep_separate_status_and_selections_as_devices_switch(self):
        w = self.window
        w.show_ready()
        w.details_button.invoke()
        w.event("mobile_connections", {"ipad": {"state": "connected"}, "iphone": {"state": "connected"}})
        printers = [{"id": "one", "name": "Workshop", "host": "192.168.1.2", "state": "printing"},
                    {"id": "two", "name": "Workshop", "host": "192.168.1.3", "state": "paused"}]
        devices = [{"device_class": "ipad", "selected_printer_id": "one"},
                   {"device_class": "iphone", "selected_printer_id": "two"}]
        w.event("printer_fleet", {"printers": printers, "devices": devices})
        table = w.printer_rows
        self.assertEqual(table.get_children(), ("one", "two"))
        self.assertEqual(table.item("one", "values"), ("192.168.1.2 · Workshop", "Printing", "iPad"))
        self.assertEqual(table.item("two", "values"), ("192.168.1.3 · Workshop", "Paused", "iPhone"))
        table.selection_set("one")
        devices[0]["selected_printer_id"] = "two"
        w.event("printer_fleet", {"printers": printers, "devices": devices})
        self.assertEqual(table.item("two", "values")[2], "iPad, iPhone")
        self.assertEqual(table.item("one", "values")[2], "—")
        self.assertEqual(table.selection(), ("one",))
        w.event("printer_fleet", {"printers": [dict(printers[1], state="unknown")],
                                  "devices": [{"device_class": "iphone", "selected_printer_id": None}]})
        self.assertEqual(table.get_children(), ("two",))
        self.assertEqual(table.item("two", "values"), ("Workshop", "No recent update", "—"))
        self.assertIn("iPad hasn’t reported", w.selection_note["text"])
        self.assertIn("iPhone has no printer selected", w.selection_note["text"])

    def test_long_roster_can_scroll_and_restart_expires_active_status(self):
        w = self.window
        w.show_ready()
        printers = [{"id": f"printer-{n}", "name": f"Printer {n}", "state": "idle"} for n in range(8)]
        w.event("printer_fleet", {"printers": printers, "devices": [
            {"device_class": "iphone", "selected_printer_id": "printer-7"}]})
        w.details_button.invoke()
        self.assert_row("iphone", True)
        self.assert_row("ipad", False)
        self.assertEqual(len(w.printer_rows.get_children()), 8)
        self.assertEqual(int(w.printer_rows["height"]), 4)
        self.assertEqual(w.fleet_scroll.winfo_manager(), "grid")
        self.assertEqual(w.printer_rows.item("printer-7", "values"), ("Printer 7", "Idle", "iPhone"))
        w.event("printer_fleet", None)
        self.assert_row("iphone", False)
        self.assertEqual(w.printer_rows.item("printer-7", "values"), ("Printer 7", "No recent update", "—"))
        w.event("running", False)
        w.event("printer_fleet", None)
        w.event("running", True)
        self.assertEqual(w.printer_rows.item("printer-7", "values"), ("Printer 7", "No recent update", "—"))
        w.event("revoked", None)
        self.assertEqual(w.printer_rows.get_children(), ("primary",))

    def test_ready_services_cannot_appear_as_connected_mobile_devices(self):
        window = self.window
        window.printer = window.relay = True
        window.show_ready()
        self.assert_row("ipad", False)
        self.assert_row("iphone", False)
        self.assertEqual(window.details.winfo_manager(), "")
        window.details_button.invoke()
        self.assertEqual(window.details.winfo_manager(), "pack")
        self.assertEqual(window.printer_rows.item("primary", "values"), ("Test printer", "Connected", "—"))
        self.assertEqual(window.relay_status.get(), "Ready")
        window.event("mobile_connections", {"ipad": {"state": "connected"}})
        self.assert_row("ipad", True)
        self.assert_row("iphone", False)
        self.assertEqual(window.details.winfo_manager(), "pack")
        window.details_button.invoke()
        self.assertEqual(window.details.winfo_manager(), "")
