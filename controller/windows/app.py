"""User-facing Windows Companion. No network work runs on the Tk UI thread."""
import argparse
import ctypes
from functools import partial
import hashlib
from pathlib import Path
from queue import Empty, Queue
import socket
import subprocess
import sys
import threading
import time
import tkinter as tk
from tkinter import messagebox, ttk

from controller.companion_identity import identity

from . import lan, printer
from .host import Host, pairing_history_complete
from .pairing import Invitation, PairingError, Pake, valid_printer
from .vault import Vault, instance

TITLE = "Polyform Slicer Companion"
BG, PANEL, EDGE = "#1b1b20", "#232329", "#393941"
TEXT, MUTED, ORANGE, GREEN = "#eeedf0", "#aaaab3", "#ff985a", "#8bd8b2"
FAILURES = {
    "code_expired": "This code expired. Create a new code to continue.",
    "code_used": "This code has used all three attempts. Wait briefly and create a new code.",
    "local_network": "No local network was available. Connect this PC to the same network as your device.",
    "pairing_interrupted": "The device disconnected before setup finished. Try pairing again.",
    "needs_printer": "Select a printer in Polyform Slicer or connect one on this PC.",
    "needs_switch": "Confirm the change of printer on your device and try again.",
    "printer_refused": "The printer refused the access code. Check the code shown on the printer.",
    "printer_unreachable": "Companion could not reach the printer. Check its address, Wi-Fi and LAN access.",
    "printer_identity_rejected": "The printer’s certificate or serial number could not be verified. Check the serial shown on the printer, its firmware and this PC’s date.",
    "report_access_denied": "The printer accepted the access code but denied status access. Check LAN permissions on the printer.",
    "setup_failed": "Setup could not finish. Check the PC’s internet connection and try again.",
    "code_not_saved": "Windows could not save the printer credentials for this account.",
    "host_start_failed": "Companion could not start. Check for another app using port 9443 and try again.",
    "host_stopping": "Companion is still stopping. Wait for it to finish before restarting.",
}
PRINTER_STATES = {
    "idle": "Idle", "preparing": "Preparing", "printing": "Printing", "paused": "Paused",
    "finished": "Finished", "failed": "Failed", "connected": "Connected",
    "offline": "Offline", "unknown": "No recent update",
}
MOBILE_NAMES = {"ipad": "iPad", "iphone": "iPhone"}
STAGES = {"saving": "Saving your printer", "preparing": "Preparing access", "starting": "Starting Companion",
          "checking": "Checking the printer"}


def startup(enabled=None):
    import winreg
    name = "PolyformSlicerCompanion"
    key_path = r"Software\Microsoft\Windows\CurrentVersion\Run"
    launcher = Path(sys.argv[0]).resolve().with_name("Polyform Slicer Companion.exe")
    command = subprocess.list2cmdline([str(launcher), "--startup"])
    if enabled is None:
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, key_path) as key:
                return winreg.QueryValueEx(key, name)[0].casefold() == command.casefold()
        except FileNotFoundError:
            return False
    if enabled and not launcher.is_file():
        raise OSError("portable_launcher_missing")
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, key_path) as key:
        if enabled:
            winreg.SetValueEx(key, name, 0, winreg.REG_SZ, command)
        else:
            try:
                winreg.DeleteValue(key, name)
            except FileNotFoundError:
                pass


class CompanionWindow:
    def __init__(self, root, vault, *, at_sign_in=False):
        self.root, self.vault = root, vault
        self.events = Queue()
        assets = Path(__file__).resolve().parent
        self.pake = Pake(assets / "studio-pake.dll")
        relay_host = (assets / "relay-host.txt").read_text(encoding="ascii").strip()
        self.host = Host(vault, assets / "printer.cer", self.emit, relay_host)
        self.release = identity()["version"]
        self.settings = vault.read("preferences") or {}
        self.running = self.relay = self.printer = False
        self.mobile_connections = {}
        self.paired_devices = self.host.saved_device_classes()
        self.printer_fleet = {}
        self.details_expanded = tk.BooleanVar(root, value=False)
        self.invitation = None
        self.cooldown_until = 0.0
        self.failed_codes = 0
        self.shutdown = threading.Event()
        self.status = tk.StringVar()
        self.autostart = tk.BooleanVar(value=startup())
        self.awake = tk.BooleanVar(value=bool(self.settings.get("awake")))
        self.page = ""
        self.discovered = []
        self.busy = False
        self.deadline = 0
        self.code = tk.StringVar()
        self.expiry = tk.StringVar()
        self.discovery_message = tk.StringVar()
        root.title(f"{TITLE} {self.release}")
        menu = tk.Menu(root)
        help_menu = tk.Menu(menu, tearoff=False)
        help_menu.add_command(label=f"About {TITLE}",
                              command=lambda: messagebox.showinfo(TITLE, f"{TITLE} {self.release}", parent=root))
        menu.add_cascade(label="Help", menu=help_menu)
        root.configure(menu=menu)
        scale = max(1, root.winfo_fpixels("1i") / 96)
        root.geometry(f"{round(660 * scale)}x{round(520 * scale)}")
        root.minsize(round(610 * scale), round(500 * scale))
        root.configure(background=BG)
        root.protocol("WM_DELETE_WINDOW", self.close_window)
        root.bind("<Escape>", lambda _event: self.cancel_pairing() if self.page == "pair" else None)
        ico = assets / "companion.ico"
        if ico.is_file():
            root.iconbitmap(str(ico))
        styles = ttk.Style(root)
        styles.theme_use("clam")
        styles.configure("Companion.TCombobox", fieldbackground=BG, background=PANEL, foreground=TEXT,
                         arrowcolor=TEXT, bordercolor=EDGE, padding=5)
        styles.map("Companion.TCombobox", fieldbackground=[("readonly", BG)], foreground=[("readonly", TEXT)])
        self.main = tk.Frame(root, background=BG)
        self.main.pack(fill="both", expand=True, padx=34, pady=25)
        if self.host.identity and self.host.identity["printer"]:
            self.show_ready()
            if not self.settings.get("paused"):
                self.host.start()
                if at_sign_in:
                    root.iconify()
        else:
            self.show_welcome()
        root.after(100, self.poll)

    def label(self, parent, text="", *, color=TEXT, size=11, weight="normal", background=BG, **options):
        return tk.Label(parent, text=text, foreground=color, background=background,
                        font=("Segoe UI", size, weight), justify="left", **options)

    def button(self, parent, title, action, *, primary=False):
        background, foreground = ("#ff762b", "#201106") if primary else ("#303039", TEXT)
        widget = tk.Button(parent, text=title, command=action, foreground=foreground, background=background,
                           activebackground=ORANGE if primary else EDGE, activeforeground=foreground,
                           font=("Segoe UI", 10, "bold"), highlightcolor=ORANGE, highlightthickness=1,
                           padx=13, pady=6, relief="flat", borderwidth=0, cursor="hand2")
        widget.pack(side="left", padx=(0, 10))
        return widget

    def layout(self, page, index, heading, details):
        if getattr(self, "_details_minimum", None):
            self.root.minsize(*self._details_minimum)
            self._details_minimum = None
        self.page = page
        self.status.set("")
        for item in self.main.winfo_children():
            item.destroy()
        steps = tk.Frame(self.main, background=BG)
        steps.pack(fill="x")
        for number, title in enumerate(("Pair device", "Connect printer", "Ready")):
            self.label(steps, title, color=ORANGE if number == index else MUTED,
                       size=9, weight="bold" if number == index else "normal").pack(side="left", padx=(0, 23))
        self.label(self.main, heading, size=25, weight="bold").pack(anchor="w", pady=(14, 2))
        self.label(self.main, details, color=MUTED, wraplength=540).pack(anchor="w")
        self.card = tk.Frame(self.main, background=PANEL, highlightbackground=EDGE, highlightthickness=1,
                             padx=19, pady=14)
        self.card.pack(fill="x", pady=(18, 15))
        self.actions = tk.Frame(self.main, background=BG)
        self.actions.pack(fill="x")
        self.label(self.main, color=ORANGE, size=10, textvariable=self.status,
                   wraplength=544).pack(anchor="w", pady=(9, 0))

    def show_welcome(self):
        self.layout("welcome", 0, "Connect your printer", "Pair through Polyform Slicer on an iPhone or iPad, "
                    "or find a printer on this PC.")
        self.show_device_rows()
        self.button(self.actions, "Find a printer", self.show_discovery)

    def show_pairing(self, device):
        if device:
            path = "Settings → Printers" if device == "iPad" else "Tools → Printers"
            instructions = f"On your {device}, open {path} in Polyform Slicer"
        else:
            instructions = "On iPad, open Settings → Printers. On iPhone, open Tools → Printers"
        needs_printer = not self.host.identity or self.host.identity["printer"] is None
        proof = " Connect your printer first using its eight-character LAN access code." if needs_printer else ""
        self.layout("pair", 0, f"Pair {device}" if device else "Pair another device",
                    instructions + ". Tap Connection or your printer. Choose Non-local connection or Set up non-local access."
                    + proof + " Select this PC and tap these six digits on the mobile keypad.")
        self.label(self.card, "Pairing code", background=PANEL, weight="bold").pack(anchor="w")
        self.code.set("··· ···")
        self.expiry.set("Preparing a secure connection…")
        self.code_field = tk.Entry(self.card, name="pairing_code", textvariable=self.code, state="readonly",
                                   takefocus=True, exportselection=False, readonlybackground=PANEL,
                                   foreground=ORANGE, relief="flat", width=8, font=("Consolas", 35, "bold"))
        self.code_field.pack(anchor="w")
        self.label(self.card, background=PANEL, color=MUTED, size=9, textvariable=self.expiry).pack(anchor="w")
        self.new_code = self.button(self.actions, "New code", lambda: self.start_pairing(device), primary=True)
        self.new_code.configure(state="disabled")
        self.button(self.actions, "Cancel", self.cancel_pairing)
        self.label(self.actions, "Use the same network.", color=MUTED, size=9).pack(side="right")
        if needs_printer:
            secondary = tk.Frame(self.main, background=BG)
            secondary.pack(fill="x", pady=(3, 0))
            self.button(secondary, "Find a printer", self.show_discovery)

    def start_pairing(self, device):
        if self.busy:
            return
        if time.monotonic() < self.cooldown_until:
            self.status.set("Wait a moment before creating another code.")
            return
        self.stop_invitation()
        self.show_pairing(device)
        self.busy = True

        def work():
            try:
                state = self.host.prepare_identity()
                selected = state["printer"]
                digest = hashlib.sha256(selected["serial"].encode()).hexdigest() if selected else None
                name = "".join(c for c in socket.gethostname() if c.isalnum() or c in " -_").strip()
                name = name.encode("utf-8")[:60].decode("utf-8", errors="ignore") or "Windows PC"
                invitation = Invitation(self.pake, state["certificate_pin"], digest, name,
                                        lan.invitation_advertisement(state["hostname"]),
                                        partial(self.host.configure, mobile_handoff=True),
                                        self.emit)
                self.invitation = invitation
                self.emit("invitation_ready", None)
                invitation.run()
            except Exception:
                self.emit("failure", "setup_failed")
                self.emit("closed", None)

        threading.Thread(target=work, name="companion-invitation", daemon=True).start()

    def stop_invitation(self):
        if self.invitation is not None:
            self.invitation.cancel()
            self.invitation = None

    def cancel_pairing(self):
        self.stop_invitation()
        self.deadline = 0
        if self.host.identity and self.host.identity["printer"]:
            self.show_ready()
        else:
            self.show_welcome()

    def show_discovery(self):
        self.stop_invitation()
        self.layout("discovery", 1, "Connect a printer", "Choose a printer on your network or enter the details shown "
                    "on its screen.")
        self.discovered = []
        self.devices = ttk.Combobox(self.card, state="readonly", style="Companion.TCombobox")
        self.devices.pack(fill="x", pady=(0, 7))
        self.devices.bind("<<ComboboxSelected>>", self.select_printer)
        self.discovery_message.set("Searching the local network…")
        self.label(self.card, background=PANEL, color=MUTED, size=9,
                   textvariable=self.discovery_message).pack(anchor="w", pady=(0, 6))
        self.fields = {}
        for field, title in (("name", "Name"), ("host", "IP address"), ("serial", "Serial number"),
                             ("access_code", "Access code")):
            row = tk.Frame(self.card, background=PANEL)
            row.pack(fill="x", pady=3)
            self.label(row, title, background=PANEL, size=10, width=14, anchor="w").pack(side="left")
            entry = tk.Entry(row, background=BG, foreground=TEXT, insertbackground=TEXT, relief="flat",
                             font=("Segoe UI", 10), show="•" if field == "access_code" else "")
            entry.pack(side="left", fill="x", expand=True, ipady=3)
            self.fields[field] = entry
        self.connect = self.button(self.actions, "Connect printer", self.connect_printer, primary=True)
        self.button(self.actions, "Scan again", self.scan)
        self.button(self.actions, "Back", self.cancel_pairing)
        self.scan()

    def scan(self):
        if getattr(self, "scanning", False):
            return
        self.scanning = True
        self.discovery_message.set("Searching the local network…")

        def work():
            try:
                self.emit("discovered", printer.discover(self.shutdown))
            except OSError:
                self.emit("discovered", [])

        threading.Thread(target=work, name="companion-discovery", daemon=True).start()

    def select_printer(self, _event):
        index = self.devices.current()
        if 0 <= index < len(self.discovered):
            for field, value in self.discovered[index].items():
                self.fields[field].delete(0, tk.END)
                self.fields[field].insert(0, value)
            self.fields["access_code"].focus_set()

    def connect_printer(self):
        if self.busy:
            return
        selected = {field: entry.get() for field, entry in self.fields.items()}
        selected["serial"] = selected["serial"].strip().upper()
        if not valid_printer(selected):
            self.status.set("Enter a name, private IPv4 address, serial number and access code.")
            return
        old = self.host.identity and self.host.identity["printer"]
        if old and old["serial"] != selected["serial"] and not messagebox.askyesno(
            TITLE, "Use this printer? Devices paired to the current printer will need to pair again.", parent=self.root
        ):
            return
        self.fields["access_code"].delete(0, tk.END)
        self.busy = True
        self.connect.configure(state="disabled")

        def work():
            try:
                self.host.configure(selected, True, lambda stage: self.emit("progress", stage), self.shutdown)
                self.emit("connected", None)
            except PairingError as error:
                self.emit("failure", str(error))
            except Exception:
                self.emit("failure", "setup_failed")
            finally:
                self.emit("closed", None)

        threading.Thread(target=work, name="companion-connect-printer", daemon=True).start()

    def show_ready(self):
        configured = (self.host.identity or {}).get("printer") or {}
        primary = next((p for p in self.printer_fleet.get("printers", []) if p.get("primary")), None)
        if primary and configured.get("serial") and primary["id"] != hashlib.sha256(configured["serial"].encode()).hexdigest():
            self.printer_fleet = {}
        heading = "Companion is running" if self.running else "Your Companion"
        self.layout("ready", 2, heading, "iPad and iPhone connections to this PC")
        self.show_device_rows()
        self.main_pairing_actions = tk.Frame(self.card, background=PANEL)
        self.main_pairing_actions.pack(fill="x")
        ttk.Separator(self.card).pack(fill="x", pady=6)
        self.details_button = tk.Checkbutton(self.card, text="Connection details", variable=self.details_expanded,
                                            command=self.show_connection_details, takefocus=True,
                                            background=PANEL, foreground=TEXT, activebackground=PANEL,
                                            activeforeground=TEXT, selectcolor=PANEL, highlightcolor=ORANGE,
                                            font=("Segoe UI", 10))
        self.details_button.pack(anchor="w")
        self.details = tk.Frame(self.card, background=PANEL)
        self.make_printer_table()
        self.relay_status = tk.StringVar()
        self.status_value("Non-local access", self.relay_status)
        self.pairing_actions = tk.Frame(self.card, background=PANEL)
        self.pair_another = self.button(self.pairing_actions, "Pair another device", lambda: self.start_pairing(None))
        self.refresh_device_rows()
        self.update_status()
        self.show_connection_details()
        checks = tk.Frame(self.main, background=BG)
        checks.pack(fill="x", before=self.actions, pady=(0, 12))
        for title, value, callback in (("Start when I sign in", self.autostart, self.set_startup),
                                       ("Keep this PC awake", self.awake, self.set_awake)):
            tk.Checkbutton(checks, text=title, variable=value, command=callback, background=BG, foreground=TEXT,
                           activebackground=BG, activeforeground=TEXT, selectcolor=PANEL,
                           font=("Segoe UI", 10), highlightcolor=ORANGE).pack(side="left", padx=(0, 16))
        self.button(self.actions, "Stop Companion" if self.running else "Start Companion", self.toggle_running)
        self.button(self.actions, "Change printer", self.show_discovery)
        self.button(self.actions, "Sign out devices", self.revoke_devices)

    def revoke_devices(self):
        if self.busy or not messagebox.askyesno(
            TITLE, "Sign out devices from this PC? They will need a new pairing code to reconnect.", parent=self.root
        ):
            return
        self.busy = True

        def work():
            try:
                self.host.revoke_devices()
                self.emit("revoked", None)
            except OSError:
                self.emit("failure", "code_not_saved")
            finally:
                self.emit("closed", None)

        threading.Thread(target=work, name="companion-sign-out", daemon=True).start()

    def show_device_rows(self):
        devices = tk.Frame(self.card, background=PANEL)
        devices.pack(fill="x")
        devices.columnconfigure(0, weight=1)
        self.device_rows = {}
        self.pairing_actions = None
        for row, (kind, name) in enumerate((("ipad", "iPad"), ("iphone", "iPhone"))):
            self.label(devices, name, background=PANEL, weight="bold").grid(row=row, column=0, sticky="w")
            status = self.label(devices, background=PANEL)
            status.grid(row=row, column=1, sticky="w", padx=(8, 16))
            actions = tk.Frame(devices, background=PANEL)
            actions.grid(row=row, column=2, sticky="e")
            self.button(actions, f"Pair {name}", lambda name=name: self.start_pairing(name))
            devices.rowconfigure(row, minsize=actions.winfo_reqheight() + 4)
            self.device_rows[kind] = (status, actions)
        self.refresh_device_rows()

    def refresh_device_rows(self):
        reporting = {device["device_class"] for device in self.printer_fleet.get("devices", [])}
        paired = self.paired_devices or set()
        unconfirmed = not pairing_history_complete(self.host.identity, self.paired_devices)
        offers_pair = False
        for kind, (status, actions) in self.device_rows.items():
            connected = self.running and (kind in reporting or
                                          self.mobile_connections.get(kind, {}).get("state") == "connected")
            if connected:
                label = "Connected"
            elif kind in paired:
                label = "Paired · Offline"
            elif unconfirmed:
                label = "Open app to check pairing"
            else:
                label = "Not paired"
            status.configure(text=label, foreground=GREEN if connected else MUTED)
            if connected or kind in paired or unconfirmed:
                actions.grid_remove()
            else:
                actions.grid()
                offers_pair = True
        if self.pairing_actions is not None:
            parent = self.details if offers_pair else self.main_pairing_actions
            self.pairing_actions.pack(in_=parent, fill="x", pady=(2, 5))

    def show_connection_details(self):
        if self.details_expanded.get():
            self.details.pack(fill="x")
            self.root.after_idle(self.fit_connection_details)
        else:
            self.details.pack_forget()
            if getattr(self, "_details_minimum", None):
                self.root.minsize(*self._details_minimum)
                self._details_minimum = None

    def fit_connection_details(self):
        if self.page != "ready" or not self.details_expanded.get():
            return
        if getattr(self, "_details_minimum", None) is None:
            self._details_minimum = self.root.minsize()
        width, height = self._details_minimum
        self.root.minsize(width, max(height, self.root.winfo_reqheight()))

    def make_printer_table(self):
        frame = tk.Frame(self.details, background=PANEL)
        frame.pack(fill="x", pady=(6, 1))
        frame.columnconfigure(0, weight=1)
        style = ttk.Style(frame)
        style.configure("Fleet.Treeview", background=PANEL, fieldbackground=PANEL, foreground=TEXT,
                        borderwidth=0, rowheight=round(self.root.winfo_fpixels("17p")))
        style.map("Fleet.Treeview", background=[("selected", EDGE)], foreground=[("selected", TEXT)])
        style.configure("Fleet.Treeview.Heading", background=BG, foreground=TEXT, relief="flat")
        self.printer_rows = ttk.Treeview(frame, columns=("name", "state", "devices"), show="headings",
                                         style="Fleet.Treeview", height=1, selectmode="browse")
        for key, title, width in (("name", "Printer", 180), ("state", "Status", 110), ("devices", "Selected on", 104)):
            self.printer_rows.heading(key, text=title, anchor="w")
            self.printer_rows.column(key, width=round(self.root.winfo_fpixels(f"{width}p")),
                                     minwidth=48, anchor="w", stretch=key == "name")
        self.printer_rows.grid(row=0, column=0, sticky="ew")
        self.fleet_scroll = ttk.Scrollbar(frame, orient="vertical", command=self.printer_rows.yview)
        self.printer_rows.configure(yscrollcommand=self.fleet_scroll.set)
        self.selection_note = self.label(frame, background=PANEL, color=MUTED, size=9, wraplength=530)
        self.selection_note.grid(row=1, column=0, columnspan=2, sticky="w")

    def expire_printer_reports(self):
        printers = self.printer_fleet.get("printers", [])
        self.printer_fleet = {"printers": [dict(p, state="unknown") for p in printers], "devices": []}

    def refresh_printer_table(self):
        fleet = self.printer_fleet
        printers = fleet.get("printers", [])
        if not printers:
            configured = (self.host.identity or {}).get("printer")
            if configured:
                printers = [{"id": "primary", "name": configured.get("name"),
                             "state": "connected" if self.printer else "unknown"}]

        selections = {}
        notes = []
        devices = fleet.get("devices", []) if self.running else []
        for kind, name in MOBILE_NAMES.items():
            reports = [device for device in devices if device["device_class"] == kind]
            for device in reports:
                selected = device.get("selected_printer_id")
                if selected:
                    selections.setdefault(selected, []).append(name)
            if any(device.get("selected_printer_id") is None for device in reports):
                notes.append(f"{name} has no printer selected.")
            elif not reports and self.running and self.mobile_connections.get(kind, {}).get("state") == "connected":
                notes.append(f"{name} hasn’t reported a selection.")
        if notes:
            self.selection_note.configure(text="  ".join(notes))
            self.selection_note.grid()
        else:
            self.selection_note.grid_remove()

        names = [p.get("name") or "Printer" for p in printers]
        current_ids = {p["id"] for p in printers}
        for row in self.printer_rows.get_children():
            if row not in current_ids:
                self.printer_rows.delete(row)
        for index, (printer, name) in enumerate(zip(printers, names)):
            key = printer["id"]
            if names.count(name) > 1 and printer.get("host"):
                name = f"{printer['host']} · {name}"
            state = PRINTER_STATES.get(printer.get("state"), "No recent update") if self.running else "No recent update"
            using = selections.get(key, [])
            selected_on = [f"{using.count(label)} {label}s" if using.count(label) > 1 else label
                           for label in MOBILE_NAMES.values() if label in using]
            values = (name, state, ", ".join(selected_on) or "—")
            if self.printer_rows.exists(key):
                if self.printer_rows.item(key, "values") != values:
                    self.printer_rows.item(key, values=values)
                if self.printer_rows.index(key) != index:
                    self.printer_rows.move(key, "", index)
            else:
                self.printer_rows.insert("", index, iid=key, values=values)
        height = min(4, max(1, len(printers)))
        self.printer_rows.configure(height=height)
        if len(printers) > height:
            self.fleet_scroll.grid(row=0, column=1, sticky="ns")
        else:
            self.fleet_scroll.grid_remove()
        if self.details_expanded.get():
            self.root.after_idle(self.fit_connection_details)

    def status_value(self, label, value):
        row = tk.Frame(self.details, background=PANEL)
        row.pack(fill="x", pady=5)
        self.label(row, label, background=PANEL, weight="bold", wraplength=320).pack(side="left")
        self.label(row, background=PANEL, color=MUTED, textvariable=value).pack(side="right")

    def update_status(self):
        if self.page == "ready":
            self.refresh_printer_table()
            self.relay_status.set("Ready" if self.relay else "Unavailable")

    def set_startup(self):
        try:
            startup(self.autostart.get())
        except OSError:
            self.autostart.set(startup())
            self.status.set("Windows could not update the sign-in setting.")

    def save_settings(self):
        try:
            self.vault.write("preferences", self.settings)
        except OSError:
            self.status.set("Windows could not save the Companion preferences.")

    def set_awake(self):
        self.settings["awake"] = self.awake.get()
        self.save_settings()
        self.apply_awake()

    def apply_awake(self):
        mode = 0x80000000 | (1 if self.awake.get() and self.running else 0)
        ctypes.windll.kernel32.SetThreadExecutionState(mode)

    def toggle_running(self):
        if self.running:
            self.settings["paused"] = True
            self.status.set("Stopping Companion…")
            threading.Thread(target=self.host.stop, daemon=True).start()
        else:
            self.settings["paused"] = False
            self.status.set("Starting Companion…")
            self.host.start()
        self.save_settings()

    def emit(self, name, value):
        self.events.put((name, value))

    def poll(self):
        while True:
            try:
                name, value = self.events.get_nowait()
            except Empty:
                break
            self.event(name, value)
        if self.page == "pair" and self.deadline:
            left = max(0, round(self.deadline - time.monotonic()))
            mins, seconds = divmod(left, 60)
            self.expiry.set(f"Expires in {mins} minutes {seconds:02d} seconds" if left else "Code expired")
        self.root.after(120, self.poll)

    def event(self, name, value):
        if name == "invitation_ready":
            if self.page != "pair":
                self.stop_invitation()
        elif name == "code" and self.page == "pair":
            code, self.deadline = value
            self.code.set(code[:3] + " " + code[3:])
        elif name == "claimed" and self.page == "pair":
            self.failed_codes = 0
            self.deadline = 0
            self.code.set("··· ···")
            self.expiry.set("Device accepted. Finishing setup…")
        elif name == "progress":
            self.status.set(STAGES[value] + "…")
        elif name == "failure":
            if value == "code_used":
                pauses = (5, 30, 60, 120, 240, 480, 600)
                self.cooldown_until = time.monotonic() + pauses[min(self.failed_codes, len(pauses) - 1)]
                self.failed_codes += 1
            self.deadline = 0
            if self.page == "pair":
                self.code.set("··· ···")
                self.expiry.set("Code unavailable")
            self.status.set(FAILURES.get(value, FAILURES["setup_failed"]))
        elif name == "closed":
            self.busy = False
            if self.page == "pair":
                self.new_code.configure(state="normal")
            elif self.page == "discovery":
                self.connect.configure(state="normal")
        elif name in ("paired", "connected"):
            self.paired_devices = self.host.saved_device_classes()
            self.settings["paused"] = False
            self.save_settings()
            self.show_ready()
            if name == "paired" and not value:
                self.status.set("Setup was delivered. Open Polyform Slicer to confirm the connection.")
            elif name == "paired":
                self.status.set("Setup confirmed. Open Polyform Slicer to check the connection.")
        elif name == "revoked":
            self.paired_devices = set()
            self.printer_fleet = {}
            self.mobile_connections = {}
            if self.page == "ready":
                self.refresh_device_rows()
                self.update_status()
            self.status.set("Devices signed out. Pair each device again to use this PC.")
        elif name == "discovered":
            self.scanning = False
            if self.page == "discovery":
                self.discovered = value
                self.devices.configure(values=[item["name"] + "  ·  " + item["host"] for item in value])
                self.discovery_message.set("Choose a result or enter the details below." if value else
                                           "No printers found. Enter the details below or scan again.")
        elif name == "running" and self.running != value:
            self.running = value
            if not value:
                self.mobile_connections = {}
                self.printer = self.relay = False
                self.expire_printer_reports()
            self.apply_awake()
            if self.page == "ready":
                self.show_ready()
        elif name == "printer_fleet":
            if value is None:
                self.expire_printer_reports()
            else:
                self.printer_fleet = value
                if "paired_devices" in value:
                    self.paired_devices = set(value["paired_devices"])
            if self.page in ("ready", "welcome"):
                self.refresh_device_rows()
            if self.page == "ready":
                self.refresh_printer_table()
        elif name == "mobile_connections":
            self.mobile_connections = value
            if self.page in ("ready", "welcome"):
                self.refresh_device_rows()
            if self.page == "ready":
                self.refresh_printer_table()
        elif name in ("printer", "relay"):
            setattr(self, name, value)
            self.update_status()
        elif name == "stale_route" and self.page == "ready":
            self.status.set("Pair your iPad or iPhone again to restore non-local access.")
        elif name == "lan" and not value and self.page == "ready":
            self.status.set("Windows could not advertise Companion on this network.")

    def close_window(self):
        # HTTPS can already be serving while discovery or the next UI poll is pending.
        if self.busy or not self.host.cancel.is_set():
            self.stop_invitation()
            self.root.iconify()
            return
        self.shutdown.set()
        self.host.stop()
        self.root.destroy()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--startup", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        from .selftest import run
        return run()
    with instance() as first:
        if not first:
            window = ctypes.windll.user32.FindWindowW(None, f"{TITLE} {identity()['version']}")
            if window:
                ctypes.windll.user32.ShowWindow(window, 9)
                ctypes.windll.user32.SetForegroundWindow(window)
            return
        root = tk.Tk()
        try:
            CompanionWindow(root, Vault(), at_sign_in=args.startup)
        except Exception:
            root.withdraw()
            messagebox.showerror(TITLE, "Companion could not open its private setup or application files. "
                                 "Check the installation and try again.", parent=root)
            root.destroy()
            return
        root.mainloop()
