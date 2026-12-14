"""Exercise the packaged launcher and a disposable, locally provisioned profile on hosted Windows."""
import os
from pathlib import Path
import secrets
import subprocess
import sys
import threading
import traceback
import time

if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
    raise SystemExit("This test requires a disposable GitHub-hosted Windows account.")

app = Path(sys.argv[1]).resolve()
launcher = app / "Polyform Slicer Companion.exe"
sys.path.insert(0, str(app))

import win32api
import win32con
import win32event
import win32gui
import win32process
import winreg

from controller.companion_identity import identity
from controller.windows.app import TITLE, startup
from controller.windows.host import Host, new_identity
from controller.windows.lan import addresses
from controller.windows.vault import Vault
from controller.windows.updater import installed_feed

title = f"{TITLE} {identity()['version']}"


def wait_for(description, probe, seconds=35):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = probe()
        if value:
            return value
        time.sleep(0.15)
    raise RuntimeError(description)


def window():
    return win32gui.FindWindow(None, title)


def launch(arguments=()):
    subprocess.run([str(launcher), *arguments], timeout=15, check=True)
    return wait_for("main window did not appear", window)


def wait_closed():
    wait_for("main window did not close", lambda: not window())


def interrupt_process(pid):
    # The child belongs to this disposable launcher and is the only app touched.
    handle = win32api.OpenProcess(win32con.PROCESS_QUERY_INFORMATION | win32con.PROCESS_TERMINATE |
                                  win32con.SYNCHRONIZE | win32con.PROCESS_VM_READ, False, pid)
    try:
        executable = win32process.GetModuleFileNameEx(handle, 0)
        if Path(executable).resolve() != (app / "runtime/pythonw.exe").resolve():
            raise RuntimeError("unexpected window owner")
        win32api.TerminateProcess(handle, 0)
        if win32event.WaitForSingleObject(handle, 10000) != win32event.WAIT_OBJECT_0:
            raise RuntimeError("app child did not exit")
    finally:
        handle.Close()
    wait_closed()


def diagnose_host(vault, state):
    """Report the source line of a suppressed server error using only the disposable profile."""
    done = threading.Event()
    host = Host(vault, app / "controller/windows/printer.cer", lambda *_: None, "relay.example.test")

    def trace(frame, event, arg):
        if frame.f_code is Host.serve.__code__ and event == "exception":
            exc_type, _, stack = arg
            where = traceback.extract_tb(stack)[-1]
            print(f"Host diagnostic: {exc_type.__name__} in {Path(where.filename).name} at line {where.lineno}", flush=True)
        return trace if frame.f_code is Host.serve.__code__ else None

    timer = threading.Timer(5, done.set)
    timer.start()
    sys.settrace(trace)
    try:
        host.serve(state, done, threading.Event())
    finally:
        sys.settrace(None)
        timer.cancel()


def main():
    if window() or (Path(os.environ["LOCALAPPDATA"]) / "PolyformSlicer Companion").exists():
        raise RuntimeError("expected a fresh Windows user profile")
    if os.environ.get("RUNNER_ARCH") == "X64":
        from win32com.shell import shell, shellcon
        programs = Path(shell.SHGetFolderPath(0, shellcon.CSIDL_PROGRAMS, 0, 0))
        os.startfile(programs / (TITLE + ".lnk"))
        first = wait_for("Start menu shortcut did not open the app", window)
    else:
        first = launch()
    if not win32gui.IsWindowVisible(first):
        raise RuntimeError("first-launch window was hidden")
    win32gui.PostMessage(first, win32con.WM_CLOSE, 0, 0)
    wait_closed()
    print("First launch and clean close passed", flush=True)

    vault = Vault()
    feed = installed_feed(vault.root)
    if os.environ.get("RUNNER_ARCH") == "X64":
        if not feed or not feed.automatic() or not feed.set_automatic(False) or feed.automatic():
            raise RuntimeError("Automatic update preference could not be disabled in the installed application")
        if installed_feed(vault.root).automatic():
            raise RuntimeError("Automatic update preference did not persist")
    elif feed is not None:
        raise RuntimeError("Portable copy admitted an in-place update")
    host_addresses = addresses()
    if not host_addresses:
        raise RuntimeError("runner requires a private local adapter")
    state = new_identity()
    state["printer"] = {"host": host_addresses[0], "serial": "FIXTURE123456", "name": "This Windows VM",
                        "access_code": secrets.token_hex(8)}
    state["activation"] = {"proxy_host": "relay.example.test", "host_username": "sr3h-" + "a" * 26,
                           "host_secret": secrets.token_hex(32)}
    vault.write("installation", state)
    # The real launch.pyw is argv[0] when a user selects Start when I sign in.
    sys.argv[0] = str(app / "launch.pyw")
    startup(True)
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Run") as key:
        command = winreg.QueryValueEx(key, "PolyformSlicerCompanion")[0]
    if command != subprocess.list2cmdline([str(launcher), "--startup"]):
        raise RuntimeError("registered sign-in command does not match this launcher")

    for cycle in range(2):
        subprocess.run(command, timeout=15, check=True)
        hwnd = wait_for("sign-in launch did not create the window", window)
        _, pid = win32process.GetWindowThreadProcessId(hwnd)

        def owned_window(minimized):
            current = window()
            if not current or win32process.GetWindowThreadProcessId(current)[1] != pid:
                return None
            return current if bool(win32gui.IsIconic(current)) == minimized else None

        try:
            wait_for("sign-in did not minimize", lambda: owned_window(True))
            wait_for("controller health unavailable with saved pairing", lambda: Host.controller_healthy(state))
            launch()
            restored = wait_for("second launch did not restore the minimized app", lambda: owned_window(False))
            win32gui.PostMessage(restored, win32con.WM_CLOSE, 0, 0)
            wait_for("running app did not stay minimized on close", lambda: owned_window(True))
            if not Host.controller_healthy(state):
                raise RuntimeError("background controller lost the paired connection")
            print(f"Sign-in, restore, background health and saved pairing passed (launch {cycle + 1})", flush=True)
        except Exception:
            if window():
                interrupt_process(pid)
            diagnose_host(vault, state)
            raise
        interrupt_process(pid)


if __name__ == "__main__":
    main()
