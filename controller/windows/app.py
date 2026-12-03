"""User-facing Windows Companion. No network work runs on the Tk UI thread."""
import argparse
import ctypes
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
from .host import Host
from .pairing import Invitation, PairingError, Pake, valid_printer
from .vault import Vault, instance

TITLE = "PolyformSlicer Companion"
BG, PANEL, EDGE = "#1b1b20", "#232329", "#393941"
TEXT, MUTED, ORANGE, GREEN = "#eeedf0", "#aaaab3", "#ff985a", "#8bd8b2"
FAILURES = {
    "code_expired": "This code expired. Create a new code to continue.",
    "code_used": "This code has used all three attempts. Wait briefly and create a new code.",
    "local_network": "No local network was available. Connect this PC to the same network as your device.",
    "pairing_interrupted": "The device disconnected before setup finished. Try pairing again.",
    "needs_printer": "Select a printer in PolyformSlicer or connect one on this PC.",
    "needs_switch": "Confirm the change of printer on your device and try again.",
    "printer_refused": "The printer refused the access code. Check the code shown on the printer.",
    "printer_unreachable": "The printer could not be verified. Check its address and network connection.",
    "setup_failed": "Setup could not finish. Check the PC’s internet connection and try again.",
    "code_not_saved": "Windows could not save the printer credentials for this account.",
    "host_start_failed": "Companion could not start. Check for another app using port 9443 and try again.",
    "host_stopping": "Companion is still stopping. Wait for it to finish before restarting.",
}
STAGES = {"saving": "Saving your printer", "preparing": "Preparing access", "starting": "Starting Companion",
          "checking": "Checking the printer"}


def startup(enabled=None):
    import winreg
    name = "PolyformSlicerCompanion"
    key_path = r"Software\Microsoft\Windows\CurrentVersion\Run"
    if enabled is None:
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, key_path) as key:
                return bool(winreg.QueryValueEx(key, name)[0])
        except FileNotFoundError:
            return False
    launcher = Path(sys.argv[0]).resolve().with_name("PolyformSlicer Companion.exe")
    if enabled and not launcher.is_file():
        raise OSError("portable_launcher_missing")
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, key_path) as key:
        if enabled:
            winreg.SetValueEx(key, name, 0, winreg.REG_SZ, subprocess.list2cmdline([str(launcher), "--startup"]))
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
        self.layout("welcome", 0, "Connect your printer", "Pair through PolyformSlicer on an iPhone or iPad, "
                    "or find a printer on this PC.")
        self.label(self.card, "Set up with one code", background=PANEL, weight="bold").pack(anchor="w")
        self.label(self.card, "Keep your PC and mobile device on the same network.",
                   background=PANEL, color=MUTED).pack(anchor="w", pady=(5, 0))
        self.button(self.actions, "Pair a device", self.start_pairing, primary=True)
        self.button(self.actions, "Find a printer", self.show_discovery)

    def show_pairing(self):
        self.layout("pair", 0, "Pair with this PC", "On your iPhone or iPad, open PolyformSlicer and choose "
                    "Pair a computer. Enter the six-digit code below.")
        self.label(self.card, "Pairing code", background=PANEL, weight="bold").pack(anchor="w")
        self.code.set("··· ···")
        self.expiry.set("Preparing a secure connection…")
        tk.Label(self.card, textvariable=self.code, background=PANEL, foreground=ORANGE,
                 font=("Consolas", 35, "bold")).pack(anchor="w")
        self.label(self.card, background=PANEL, color=MUTED, size=9, textvariable=self.expiry).pack(anchor="w")
        self.new_code = self.button(self.actions, "New code", self.start_pairing, primary=True)
        self.new_code.configure(state="disabled")
        self.button(self.actions, "Cancel", self.cancel_pairing)
        self.label(self.actions, "Use the same network.", color=MUTED, size=9).pack(side="right")
        if not self.host.identity or self.host.identity["printer"] is None:
            secondary = tk.Frame(self.main, background=BG)
            secondary.pack(fill="x", pady=(3, 0))
            self.button(secondary, "Find a printer", self.show_discovery)

    def start_pairing(self):
        if self.busy:
            return
        if time.monotonic() < self.cooldown_until:
            self.status.set("Wait a moment before creating another code.")
            return
        self.stop_invitation()
        self.show_pairing()
        self.busy = True

        def work():
            try:
                state = self.host.prepare_identity()
                selected = state["printer"]
                digest = hashlib.sha256(selected["serial"].encode()).hexdigest() if selected else None
                name = "".join(c for c in socket.gethostname() if c.isalnum() or c in " -_").strip()
                name = name.encode("utf-8")[:60].decode("utf-8", errors="ignore") or "Windows PC"
                invitation = Invitation(self.pake, state["certificate_pin"], digest, name,
                                        lan.invitation_advertisement(state["hostname"]), self.host.configure,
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
        heading = "Companion is running" if self.running else "Your Companion"
        self.layout("ready", 2, heading, "This PC connects your printer to PolyformSlicer.")
        self.printer_status = tk.StringVar()
        self.relay_status = tk.StringVar()
        self.status_value(self.host.identity["printer"]["name"], self.printer_status)
        self.status_value("Access away from home", self.relay_status)
        self.update_status()
        checks = tk.Frame(self.main, background=BG)
        checks.pack(fill="x", before=self.actions, pady=(0, 12))
        for title, value, callback in (("Start when I sign in", self.autostart, self.set_startup),
                                       ("Keep this PC awake", self.awake, self.set_awake)):
            tk.Checkbutton(checks, text=title, variable=value, command=callback, background=BG, foreground=TEXT,
                           activebackground=BG, activeforeground=TEXT, selectcolor=PANEL,
                           font=("Segoe UI", 10), highlightcolor=ORANGE).pack(side="left", padx=(0, 16))
        self.button(self.actions, "Pair a device", self.start_pairing, primary=True)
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

    def status_value(self, label, value):
        row = tk.Frame(self.card, background=PANEL)
        row.pack(fill="x", pady=5)
        self.label(row, label, background=PANEL, weight="bold", wraplength=320).pack(side="left")
        self.label(row, background=PANEL, color=GREEN, textvariable=value).pack(side="right")

    def update_status(self):
        if self.page == "ready":
            self.printer_status.set("Connected" if self.printer else "Connecting…" if self.running else "Stopped")
            self.relay_status.set("Available" if self.relay else "Unavailable")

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
            self.settings["paused"] = False
            self.save_settings()
            self.show_ready()
            if name == "paired" and not value:
                self.status.set("Setup was delivered. Open PolyformSlicer to confirm the connection.")
            elif name == "paired":
                self.status.set("Your device confirmed the connection.")
        elif name == "revoked":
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
            self.apply_awake()
            if self.page == "ready":
                self.show_ready()
        elif name in ("printer", "relay"):
            setattr(self, name, value)
            self.update_status()
        elif name == "stale_route" and self.page == "ready":
            self.status.set("Pair a device again to renew access away from home.")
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
