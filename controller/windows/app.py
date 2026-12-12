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


def printer_field_error(selected):
    """Use the wire validator for each field. Never echo the access code."""
    probe = dict(name="Printer", host="192.168.1.1", serial="0000000000", access_code="x")
    for field, message in (
        ("name", "Enter a printer name of up to 80 characters."),
        ("host", "Enter the printer’s private IPv4 address, for example 192.168.1.25."),
        ("serial", "Enter the serial number from the printer, 10–32 letters or digits."),
        ("access_code", "Enter the printer’s LAN access code from its network settings."),
    ):
        probe[field] = selected[field]
        if not valid_printer(probe):
            return field, message
    return None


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
    scale = 1
    advertised = None
    stale_route = False
    starting = False
    relay_checked = False
    printer_checked = False
    startup_available = True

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
        self.autostart = tk.BooleanVar()
        try:
            self.autostart.set(startup())
        except OSError:
            # A restricted Run key must not block access to existing pairings.
            self.startup_available = False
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
        scale = self.scale = max(1, root.winfo_fpixels("1i") / 96)
        root.geometry(f"{round(680 * scale)}x{min(round(560 * scale), root.winfo_screenheight() - 100)}")
        root.minsize(round(620 * scale), round(390 * scale))
        root.configure(background=BG)
        root.protocol("WM_DELETE_WINDOW", self.close_window)
        root.bind("<Escape>", lambda _event: self.cancel_pairing() if self.page in ("pair", "discovery") else None)
        ico = assets / "companion.ico"
        if ico.is_file():
            root.iconbitmap(str(ico))
        styles = ttk.Style(root)
        styles.theme_use("clam")
        for style, bg, fg in (("Action.TButton", "#303039", TEXT), ("Primary.TButton", "#ff873d", "#201106")):
            styles.configure(style, font=("Segoe UI", 10, "bold"), background=bg, foreground=fg,
                             bordercolor=bg, darkcolor=bg, lightcolor=bg, focuscolor=fg,
                             padding=(11, 6), anchor="center")
            styles.map(style, foreground=[("disabled", MUTED)],
                       background=[("disabled", EDGE), ("active", ORANGE if style == "Primary.TButton" else EDGE)],
                       bordercolor=[("disabled", EDGE), ("focus", TEXT)],
                       lightcolor=[("disabled", EDGE), ("focus", TEXT)],
                       darkcolor=[("disabled", EDGE), ("focus", TEXT)])
        styles.configure("Companion.TCombobox", fieldbackground=BG, background=PANEL, foreground=TEXT,
                         arrowcolor=TEXT, bordercolor=EDGE, padding=5)
        styles.map("Companion.TCombobox", fieldbackground=[("readonly", BG)], foreground=[("readonly", TEXT)])
        # Keep actions and feedback visible even on small displays at high scaling.
        self.footer = tk.Frame(root, background=BG)
        self.footer.pack(side="bottom", fill="x", padx=24, pady=(4, 12))
        canvas = tk.Canvas(root, background=BG, highlightthickness=0, takefocus=False)
        scroll = ttk.Scrollbar(root, orient="vertical", command=canvas.yview)
        canvas.configure(yscrollcommand=scroll.set)
        canvas.pack(side="left", fill="both", expand=True)
        self.main = tk.Frame(canvas, background=BG, padx=24, pady=15)
        body = canvas.create_window(0, 0, window=self.main, anchor="nw")

        def fit(_event):
            canvas.itemconfigure(body, width=canvas.winfo_width())
            canvas.configure(scrollregion=canvas.bbox(body))
            if self.main.winfo_reqheight() > canvas.winfo_height():
                scroll.pack(side="right", fill="y", before=canvas)
            else:
                scroll.pack_forget()

        def reveal(event):
            widget = event.widget
            if not str(widget).startswith(str(self.main) + "."):
                return
            top = widget.winfo_rooty() - canvas.winfo_rooty()
            bottom = top + widget.winfo_height()
            if top < 0 or bottom > canvas.winfo_height():
                delta = top - 6 if top < 0 else bottom - canvas.winfo_height() + 6
                canvas.yview_moveto((canvas.canvasy(0) + delta) / max(1, self.main.winfo_height()))

        self.viewport = canvas
        canvas.bind("<Configure>", fit)
        self.main.bind("<Configure>", fit)
        root.bind("<FocusIn>", reveal)
        root.bind("<MouseWheel>", lambda e: canvas.yview_scroll(-1 if e.delta > 0 else 1, "units")
                  if not isinstance(e.widget, (ttk.Treeview, ttk.Combobox)) else None)
        if self.host.identity and self.host.identity["printer"]:
            self.starting = not self.settings.get("paused")
            self.show_ready()
            if self.starting:
                self.host.start()
                if at_sign_in:
                    root.iconify()
        else:
            self.show_welcome()
        root.after(100, self.poll)

    def label(self, parent, text="", *, color=TEXT, size=11, weight="normal", background=BG, **options):
        if "wraplength" in options:
            options["wraplength"] = round(options["wraplength"] * self.scale)
        return tk.Label(parent, text=text, foreground=color, background=background,
                        font=("Segoe UI", size, weight), justify="left", **options)

    def button(self, parent, title, action, *, primary=False):
        widget = ttk.Button(parent, text=title, command=action, cursor="hand2",
                            style="Primary.TButton" if primary else "Action.TButton")

        def activate(_event):
            widget.invoke()
            return "break"

        widget.bind("<Return>", activate)
        widget.pack(side="left", padx=(0, 10))
        return widget

    def layout(self, page, section, heading, details):
        self.page = page
        self.status.set("")
        footer = getattr(self, "footer", self.main)
        for parent in {self.main, footer}:
            for item in parent.winfo_children():
                item.destroy()
        if hasattr(self, "viewport"):
            self.viewport.yview_moveto(0)
        self.label(self.main, section, color=ORANGE, size=10, weight="bold").pack(anchor="w")
        self.heading = self.label(self.main, heading, size=22, weight="bold")
        self.heading.pack(anchor="w", pady=(6, 3))
        self.description = self.label(self.main, details, color=MUTED, wraplength=545)
        self.description.pack(anchor="w")
        self.card = tk.Frame(self.main, background=PANEL, highlightbackground=EDGE, highlightthickness=1,
                             padx=16, pady=10)
        self.card.pack(fill="x", pady=(14, 0))
        self.label(footer, color=ORANGE, size=10, textvariable=self.status,
                   wraplength=544).pack(anchor="w", pady=(0, 6))
        self.actions = tk.Frame(footer, background=BG)
        self.actions.pack(fill="x")

    def show_welcome(self):
        self.layout("welcome", "Away from home", "Pair your iPad or iPhone",
                    "Start on the same network as this PC and your printer. Once paired, keep Companion running "
                    "and this PC awake to use your printer while away.")
        self.label(self.card, "Printer already set up in Polyform Slicer?", weight="bold",
                   background=PANEL).pack(anchor="w", pady=(0, 7))
        self.show_device_rows()
        alternative = tk.Frame(self.main, background=BG)
        alternative.pack(fill="x", pady=(18, 2))
        self.label(alternative, "No printer set up yet?", weight="bold").pack(side="left", padx=(0, 16))
        self.button(alternative, "Find a printer", self.show_discovery)
        self.label(self.main, "Same network only? Connect directly in the app. USB export on iPad works offline. "
                   "Neither needs Companion.", color=MUTED, size=10, wraplength=540).pack(anchor="w", pady=(16, 0))
        self.device_rows["ipad"][1].winfo_children()[0].focus_set()

    def show_pairing(self, device):
        if device:
            path = "Settings → Connection" if device == "iPad" else "Printer → Set up or Connection"
            instructions = f"On your {device}, open {path}."
        else:
            instructions = "iPad    Settings → Connection\niPhone    Printer → Set up or Connection"
        self.layout("pair", "Away from home", f"Pair {device}" if device else "Pair another device",
                    instructions + "\nIn Polyform Slicer, choose Away from home or Set up away access. "
                    "Enter these six digits. Older versions call it non-local access.")
        self.label(self.card, "Companion pairing code", background=PANEL, weight="bold").pack(anchor="w")
        self.code.set("··· ···")
        self.expiry.set("Preparing a secure connection…")
        tk.Label(self.card, textvariable=self.code, background=PANEL, foreground=ORANGE,
                 font=("Consolas", 35, "bold")).pack(anchor="w")
        self.label(self.card, background=PANEL, color=MUTED, size=9, textvariable=self.expiry).pack(anchor="w")
        self.label(self.main, "Keep both devices on the same network during setup. Use the printer’s LAN access "
                   "code only when adding the printer.", color=MUTED, size=10, wraplength=540).pack(anchor="w", pady=(12, 0))
        self.new_code = self.button(self.actions, "New code", lambda: self.start_pairing(device), primary=True)
        self.new_code.configure(state="disabled")
        self.button(self.actions, "Cancel", self.cancel_pairing).focus_set()
        if not self.host.identity or self.host.identity["printer"] is None:
            self.button(self.actions, "Find a printer", self.show_discovery)

    def start_pairing(self, device):
        if self.busy:
            return
        if time.monotonic() < self.cooldown_until:
            wait = max(1, int(self.cooldown_until - time.monotonic() + 0.999))
            self.status.set(f"Try pairing again in {wait} seconds.")
            return
        self.cooldown_until = 0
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
        if self.page == "discovery" and self.busy:
            return
        self.stop_invitation()
        self.deadline = 0
        self.code.set("")
        if self.host.identity and self.host.identity["printer"]:
            self.show_ready()
        else:
            self.show_welcome()

    def show_discovery(self):
        self.stop_invitation()
        self.code.set("")
        self.deadline = 0
        self.layout("discovery", "Printer setup", "Connect a printer",
                    "Choose a result or enter details from the printer’s screen. Use its LAN access code here. "
                    "You’ll pair your iPad or iPhone separately.")
        self.discovered = []
        self.devices = ttk.Combobox(self.card, state="disabled", style="Companion.TCombobox")
        self.devices.set("Searching…")
        self.devices.pack(fill="x", pady=(0, 7))
        self.devices.bind("<<ComboboxSelected>>", self.select_printer)
        self.discovery_message.set("Searching the local network…")
        self.label(self.card, background=PANEL, color=MUTED, size=9, wraplength=505,
                   textvariable=self.discovery_message).pack(anchor="w", pady=(0, 6))
        self.fields = {}
        for field, title in (("name", "Name"), ("host", "IP address"), ("serial", "Serial number"),
                             ("access_code", "LAN access code")):
            row = tk.Frame(self.card, background=PANEL)
            row.pack(fill="x", pady=3)
            self.label(row, title, background=PANEL, size=10, width=16, anchor="w").pack(side="left")
            entry = tk.Entry(row, background=BG, foreground=TEXT, insertbackground=TEXT, relief="flat",
                             highlightcolor=ORANGE, highlightbackground=EDGE, highlightthickness=2,
                             font=("Segoe UI", 10), show="•" if field == "access_code" else "")
            entry.bind("<Return>", lambda _event: self.connect_printer())
            entry.pack(side="left", fill="x", expand=True, ipady=3)
            self.fields[field] = entry
        self.connect = self.button(self.actions, "Connect printer", self.connect_printer, primary=True)
        self.rescan = self.button(self.actions, "Scan again", self.scan)
        self.back = self.button(self.actions, "Back", self.cancel_pairing)
        saved = (self.host.identity or {}).get("printer")
        if saved:
            for key in ("name", "host", "serial"):
                self.fields[key].insert(0, saved.get(key, ""))
        self.fields["name"].focus_set()
        self.scan()

    def scan(self):
        self.rescan.configure(state="disabled")
        if getattr(self, "scanning", False):
            return
        self.scanning = True
        self.discovery_message.set("Searching the local network…")

        def work():
            try:
                self.emit("discovered", printer.discover(self.shutdown))
            except OSError:
                self.emit("discovered", None)

        threading.Thread(target=work, name="companion-discovery", daemon=True).start()

    def select_printer(self, _event):
        index = self.devices.current()
        if 0 <= index < len(self.discovered):
            self.fields["access_code"].delete(0, tk.END)
            for field in ("name", "host", "serial"):
                self.fields[field].delete(0, tk.END)
                self.fields[field].insert(0, self.discovered[index][field])
            self.status.set("")
            self.fields["access_code"].focus_set()

    def connect_printer(self):
        if self.busy:
            return
        selected = {field: entry.get() for field, entry in self.fields.items()}
        for field in ("name", "host"):
            selected[field] = selected[field].strip()
        selected["serial"] = selected["serial"].strip().upper()
        if not valid_printer(selected):
            field, message = printer_field_error(selected)
            self.status.set(message)
            self.fields[field].focus_set()
            return
        old = self.host.identity and self.host.identity["printer"]
        if old and old["serial"] != selected["serial"] and not messagebox.askyesno(
            TITLE, "Use this printer? Devices paired to the current printer will need to pair again.", parent=self.root,
            default=messagebox.NO
        ):
            return
        self.fields["access_code"].delete(0, tk.END)
        self.busy = True
        self.status.set("Checking printer…")
        for widget in (self.connect, self.rescan, self.back, self.devices, *self.fields.values()):
            widget.configure(state="disabled")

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
        heading = "Companion is running" if self.running else (
            "Starting Companion…" if self.starting else "Companion is stopped")
        self.layout("ready", "This PC", heading, "")
        self.relay_status = tk.StringVar()
        self.status_value("Away from home", self.relay_status)
        self.make_printer_table()
        ttk.Separator(self.card).pack(fill="x", pady=7)
        self.show_device_rows()
        self.main_pairing_actions = tk.Frame(self.card, background=PANEL)
        self.main_pairing_actions.pack(fill="x")
        ttk.Separator(self.card).pack(fill="x", pady=6)
        self.details_button = tk.Checkbutton(self.card, text="Connection details and settings", variable=self.details_expanded,
                                            command=self.show_connection_details, takefocus=True,
                                            background=PANEL, foreground=TEXT, activebackground=PANEL,
                                            activeforeground=TEXT, selectcolor=PANEL, highlightcolor=ORANGE,
                                            font=("Segoe UI", 10))
        self.details_button.pack(anchor="w")
        self.details = tk.Frame(self.card, background=PANEL)
        self.pairing_actions = tk.Frame(self.card, background=PANEL)
        self.pair_another = self.button(self.pairing_actions, "Pair another device", lambda: self.start_pairing(None))
        checks = tk.Frame(self.details, background=PANEL)
        checks.pack(fill="x", pady=5)
        for title, value, callback in (("Start when I sign in", self.autostart, self.set_startup),
                                       ("Keep this PC awake", self.awake, self.set_awake)):
            if value is self.autostart and not self.startup_available:
                self.label(checks, "Sign-in setting unavailable", color=MUTED,
                           background=PANEL, size=10).pack(side="left", padx=(0, 16))
                continue
            tk.Checkbutton(checks, text=title, variable=value, command=callback, background=PANEL, foreground=TEXT,
                           activebackground=PANEL, activeforeground=TEXT, selectcolor=PANEL, takefocus=True,
                           font=("Segoe UI", 10), highlightcolor=ORANGE).pack(side="left", padx=(0, 16))
        account = tk.Frame(self.card, background=PANEL)
        account.pack(in_=self.details, side="right", pady=4)
        self.button(account, "Sign out devices", self.revoke_devices)
        self.run_button = self.button(self.actions, "Stop Companion" if self.running else "Start Companion",
                                      self.toggle_running, primary=not self.running)
        if self.starting:
            self.run_button.configure(state="disabled")
        self.button(self.actions, "Change printer", self.show_discovery)
        self.refresh_device_rows()
        self.update_status()
        self.show_connection_details()
        first = next((a.winfo_children()[0] for _, a in self.device_rows.values() if a.winfo_manager()), None)
        target = first or self.details_button
        if not self.running:
            target = self.run_button
        elif self.stale_route:
            target = self.pair_another
        target.focus_set()

    def revoke_devices(self):
        if self.busy or not messagebox.askyesno(
            TITLE, "Sign out all iPads and iPhones from this PC? This clears the additional printer list. "
            "Each device will need a new pairing code. Your main printer stays saved.", parent=self.root,
            default=messagebox.NO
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
            actions.grid(row=row, column=2, sticky="e", pady=3)
            self.button(actions, f"Pair {name}", lambda name=name: self.start_pairing(name), primary=True)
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
            recover = self.stale_route and self.running
            parent = self.details if offers_pair and not recover else self.main_pairing_actions
            self.pair_another.configure(text="Pair again" if recover else "Pair another device",
                                        style="Primary.TButton" if recover else "Action.TButton")
            self.pairing_actions.pack(in_=parent, fill="x", pady=(2, 5))

    def show_connection_details(self):
        if self.details_expanded.get():
            self.details.pack(fill="x")
            if hasattr(self, "viewport"):
                self.root.after_idle(self.reveal_settings)
        else:
            self.details.pack_forget()

    def reveal_settings(self):
        if self.page == "ready" and self.details_expanded.get():
            self.main.update_idletasks()
            self.viewport.yview_moveto(1)

    def make_printer_table(self):
        frame = tk.Frame(self.card, background=PANEL)
        frame.pack(fill="x", pady=(6, 1))
        frame.columnconfigure(0, weight=1)
        style = ttk.Style(frame)
        style.configure("Fleet.Treeview", background=PANEL, fieldbackground=PANEL, foreground=TEXT,
                        borderwidth=0, rowheight=round(self.root.winfo_fpixels("17p")))
        style.map("Fleet.Treeview", background=[("selected", EDGE)], foreground=[("selected", TEXT)])
        style.configure("Fleet.Treeview.Heading", background=BG, foreground=TEXT, relief="flat")
        self.printer_rows = ttk.Treeview(frame, columns=("name", "state", "devices"), show="headings", takefocus=True,
                                         style="Fleet.Treeview", height=1, selectmode="browse")
        for key, title, width in (("name", "Printer", 145), ("state", "Status", 113), ("devices", "Selected on", 120)):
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

    def status_value(self, label, value):
        row = tk.Frame(self.card, background=PANEL)
        row.pack(fill="x", pady=(0, 2))
        self.label(row, label, background=PANEL, weight="bold", wraplength=320).pack(side="left")
        self.relay_label = self.label(row, background=PANEL, color=MUTED, textvariable=value)
        self.relay_label.pack(side="right")

    def update_status(self):
        if self.page == "ready":
            self.refresh_printer_table()
            if self.starting:
                state, hint = "Starting…", "Checking this PC’s connections…"
            elif not self.running:
                state, hint = "Stopped", "Start Companion to reconnect. Your printers and pairings stay saved."
            elif self.stale_route:
                state, hint = "Pair again", "Pair again on the same network to restore access away from home."
            elif not self.relay:
                state = "Unavailable" if self.relay_checked else "Checking…"
                hint = "Check this PC’s internet connection." if self.relay_checked else "Checking access away from home…"
            else:
                state = "Ready"
                hint = "Keep this PC awake. Closing the window keeps Companion running."
            if self.running and not self.stale_route:
                if self.advertised is False:
                    hint = "Discovery failed. Check Windows Firewall permissions for your private network."
                elif any(row.get("state") == "offline" for row in self.printer_fleet.get("printers", [])):
                    hint = "Printer offline. Check its power, Wi-Fi and LAN access on this network."
                elif self.printer_checked and not self.printer:
                    hint = "This PC can’t reach the main printer. Check its address and LAN access code."
                elif (self.relay and not self.paired_devices
                      and pairing_history_complete(self.host.identity, self.paired_devices)):
                    hint = "Pair your iPad or iPhone on the same network as this PC."
                elif self.relay and self.paired_devices and not self.printer_fleet.get("devices") and not any(
                        row.get("state") == "connected" for row in self.mobile_connections.values()):
                    hint = "Open Polyform Slicer on a paired device to reconnect."
            self.relay_status.set(state)
            self.relay_label.configure(foreground=GREEN if state == "Ready" else MUTED)
            self.description.configure(text=hint)

    def set_startup(self):
        try:
            startup(self.autostart.get())
        except OSError:
            self.autostart.set(not self.autostart.get())
            self.status.set("Windows could not change the sign-in setting. Check Startup under Settings → Apps.")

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
        self.run_button.configure(state="disabled")
        if self.running:
            self.settings["paused"] = True
            self.status.set("Stopping Companion…")
            threading.Thread(target=self.host.stop, daemon=True).start()
        else:
            self.starting = True
            self.relay_checked = self.printer_checked = False
            self.heading.configure(text="Starting Companion…")
            self.update_status()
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
        if self.page == "pair":
            self.update_timer()
        self.root.after(120, self.poll)

    def update_timer(self):
        now = time.monotonic()
        if self.deadline:
            left = max(0, int(self.deadline - now + 0.999))
            mins, seconds = divmod(left, 60)
            self.expiry.set(f"Expires in {mins}:{seconds:02d}" if left else "Code expired")
            if not left:
                self.code.set("··· ···")
        elif not self.busy and self.cooldown_until:
            left = max(0, int(self.cooldown_until - now + 0.999))
            if left:
                self.expiry.set(f"New code available in {left} seconds")
            else:
                self.cooldown_until = 0
                self.expiry.set("Ready for a new code")
                self.new_code.configure(state="normal")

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
            if value in ("host_start_failed", "host_stopping") and self.page == "ready":
                self.starting = False
                self.show_ready()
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
                if self.cooldown_until > time.monotonic():
                    self.update_timer()
                else:
                    self.new_code.configure(state="normal")
                    self.new_code.focus_set()
            elif self.page == "discovery":
                for widget in (self.connect, self.back, *self.fields.values()):
                    widget.configure(state="normal")
                if not self.scanning:
                    self.rescan.configure(state="normal")
                self.devices.configure(state="readonly" if self.discovered else "disabled")
                if self.status.get():
                    self.fields["access_code"].focus_set()
        elif name in ("paired", "connected"):
            self.stale_route = False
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
                self.discovered = value or []
                self.devices.set("Choose a printer…" if value else "Manual entry")
                if not self.busy:
                    self.rescan.configure(state="normal")
                    self.devices.configure(state="readonly" if value else "disabled")
                self.devices.configure(values=[item["name"] + "  ·  " + item["host"] for item in self.discovered])
                if value is None:
                    self.discovery_message.set("Scan unavailable. Check private network permissions or enter details below.")
                elif value:
                    self.discovery_message.set("Select a printer or fill in the fields below.")
                    if (not self.busy and not any(entry.get() for entry in self.fields.values())
                            and self.root.focus_get() is self.fields["name"]):
                        self.devices.focus_set()
                else:
                    self.discovery_message.set("No printers found. Check Wi-Fi and Windows Firewall, or enter details below.")
        elif name == "running" and self.running != value:
            self.starting = False
            self.running = value
            if not value:
                self.mobile_connections = {}
                self.printer = self.relay = False
                self.relay_checked = False
                self.advertised = None
                self.expire_printer_reports()
            self.apply_awake()
            if self.page == "ready":
                failure = self.status.get() if self.status.get() in FAILURES.values() else ""
                self.show_ready()
                if failure and not value:
                    self.status.set(failure)
        elif name == "printer_fleet":
            if value is None:
                self.expire_printer_reports()
            else:
                self.printer_fleet = value
                if "paired_devices" in value:
                    self.paired_devices = set(value["paired_devices"])
            if self.page in ("ready", "welcome"):
                self.refresh_device_rows()
            self.update_status()
        elif name == "mobile_connections":
            self.mobile_connections = value
            if self.page in ("ready", "welcome"):
                self.refresh_device_rows()
            self.update_status()
        elif name in ("printer", "relay"):
            if name == "printer":
                self.printer_checked = True
            else:
                self.relay_checked = True
                if value and self.stale_route:
                    self.stale_route = False
                    if self.page == "ready":
                        self.refresh_device_rows()
            setattr(self, name, value)
            self.update_status()
        elif name == "stale_route":
            self.stale_route = True
            if self.page == "ready":
                self.refresh_device_rows()
                self.update_status()
        elif name == "lan":
            self.advertised = value
            self.update_status()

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
