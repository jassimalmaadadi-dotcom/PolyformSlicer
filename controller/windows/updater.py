"""Per-user Windows update transaction. The verified helper runs outside Programs."""
from contextlib import ExitStack, suppress
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile
import time

from controller.companion_identity import identity
from controller.update_feed import UpdateFeed
from . import vault
from .update_package import PRODUCT, UNINSTALL, extract_update, number, payload_receipt, signed_receipt
from .verify_previous import discard_tree

LAUNCHER = PRODUCT + ".exe"
KEY = r"Software\Microsoft\Windows\CurrentVersion\Uninstall\PolyformSlicerCompanion"
RECOVERY = r"Software\Microsoft\Windows\CurrentVersion\RunOnce"
RECOVERY_NAME = "PolyformSlicerCompanionUpdate"
PROFILE = ("installation", "preferences", "further-printer-routes", "print-printers", "pending")
HERE = Path(__file__).resolve().parents[2]


def helper_command(helper, operation):
    return [str(helper / "runtime/pythonw.exe"), "-I", "-B", str(helper / "launch.pyw"), operation]


def require(ok):
    if not ok:
        raise ValueError("update safety check failed")


def read(path):
    require(vault.file_info(path).st_size <= 1024 * 1024)
    return json.loads(path.read_bytes())


def write(path, value):
    vault.write_private(path, json.dumps(value, sort_keys=True).encode())


def snapshot(root):
    """Keep only the encrypted, current-account bytes. The helper never decrypts them."""
    result = {}
    for name in PROFILE:
        path = root / (name + ".dpapi")
        if os.path.lexists(path):
            require(vault.file_info(path).st_size <= 65536)
            result[name] = path.read_bytes().hex()
    return result


def restore(root, before):
    current = snapshot(root)
    require(set(before).issubset(PROFILE))
    for name in PROFILE:
        if before.get(name) == current.get(name):
            continue
        path = root / (name + ".dpapi")
        if name in before:
            vault.write_private(path, bytes.fromhex(before[name]))
        else:
            path.unlink()
    require(snapshot(root) == before)


def move(source, target):
    require(not os.path.lexists(target))
    if os.name == "nt":
        import win32file
        win32file.MoveFileEx(str(source), str(target), vault.MOVEFILE_WRITE_THROUGH)
    else:
        source.rename(target)


class WindowsInstall:
    def __init__(self):
        local = Path(os.environ["LOCALAPPDATA"])
        self.app = local / "Programs" / PRODUCT
        self.release_lock = lambda: None
        self.reacquire_lock = lambda: None
        self.profile = vault.secure_directory(local / "PolyformSlicer Companion", protected=True)
        self.root = vault.secure_directory(self.profile / "updates", create=True, protected=True)
        require(self.app.parent.resolve(strict=True) == self.app.parent)
        require(self.root.stat().st_dev == self.app.parent.stat().st_dev)

    def registered(self):
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, KEY) as key:
            require(winreg.QueryValueEx(key, "InstallLocation")[0] == str(self.app))
            require(winreg.QueryValueEx(key, "UninstallString")[0] == f'"{self.app / UNINSTALL}"')
            return winreg.QueryValueEx(key, "DisplayVersion")[0]

    def register(self, version):
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, KEY, 0, winreg.KEY_SET_VALUE) as key:
            winreg.SetValueEx(key, "DisplayVersion", 0, winreg.REG_SZ, version)
            winreg.FlushKey(key)
        require(self.registered() == version)

    def recovery(self, arm):
        import winreg
        # The recovery interpreter is the same one already running this
        # private helper. Recovery is independent of the installed launcher.
        command = subprocess.list2cmdline(helper_command(self.root / "helper", "--recover-update"))
        require(len(command) < 260)
        with winreg.CreateKeyEx(winreg.HKEY_CURRENT_USER, RECOVERY, 0,
                                winreg.KEY_QUERY_VALUE | winreg.KEY_SET_VALUE) as key:
            try:
                require(winreg.QueryValueEx(key, RECOVERY_NAME)[0] == command)
            except FileNotFoundError:
                if not arm:
                    return
            if arm:
                winreg.SetValueEx(key, RECOVERY_NAME, 0, winreg.REG_SZ, command)
            else:
                winreg.DeleteValue(key, RECOVERY_NAME)
            winreg.FlushKey(key)

    def restart(self, minimized):
        self.release_lock()
        subprocess.Popen([str(self.app / LAUNCHER), *(["--startup"] if minimized else [])], cwd=self.app)

    def probe_launcher(self, folder, plan):
        # Exercise the Start / sign-in executable before replacement and
        # again at the installed path. A zero exit without proof fails.
        probe = self.root / "launcher.json"
        probe.unlink(missing_ok=True)
        subprocess.run([str(folder / LAUNCHER), "--update-probe"], cwd=folder, check=True, timeout=25)
        require(read(probe) == [plan["nonce"], folder.name])

    def trial(self, plan):
        self.probe_launcher(self.app, plan)
        self.release_lock()
        # Hold the process handle for this trial only. A timeout cannot kill
        # an existing Companion, an unrelated Python process, or another user.
        process = subprocess.Popen([str(self.app / "runtime/pythonw.exe"), "-I", "-B",
                                    str(self.app / "launch.pyw"), "--update-trial", plan["nonce"]], cwd=self.app)
        try:
            deadline = time.monotonic() + 45
            while time.monotonic() < deadline and process.poll() is None:
                ready = self.root / "healthy.json"
                if ready.exists() and read(ready) == [plan["nonce"], process.pid]:
                    require(snapshot(self.profile) == plan["profile"] and process.poll() is None)
                    return process
                time.sleep(.15)
            raise TimeoutError("Companion did not start")
        except Exception:
            stop_trial(process)
            raise


def stop_trial(process):
    if process.poll() is None:
        process.terminate()
    process.wait(timeout=15)


class Transaction:
    def __init__(self, install):
        self.install = install
        self.root = install.root
        self.app = install.app
        self.helper = self.root / "helper"
        self.candidate = self.root / "candidate"
        self.backup = self.root / "previous"
        self.journal = self.root / "transaction.json"
        self.request = self.root / "request.json"
        self.failure = self.root / "failed.json"

    def prepare(self, feed, manual):
        require(not self.journal.exists())
        record = feed.ready(manual=manual)
        require(record is not None)
        if not manual and self.failure.exists() and read(self.failure) == record.sha256:
            return None  # No automatic retry loop for a build that failed health.
        old = payload_receipt(self.app)
        require(old["release"]["version"] == self.install.registered())
        require(number(old["release"]["version"]) == feed.current)
        self.cleanup()
        for folder in (self.helper, self.candidate, self.backup):
            require(not os.path.lexists(folder))
        # No fixed staging directory exists until both copies are complete and
        # a receipt is durable. A process exit cannot wedge the next check.
        with tempfile.TemporaryDirectory(prefix="prepare-", dir=self.root) as scratch:
            source = Path(scratch) / "h"
            candidate = Path(scratch) / "c"
            new = extract_update(record, source, old["release"])
            shutil.copytree(source, candidate, symlinks=True)
            payload_receipt(candidate, expected=new)
            plan = dict(old=old, new=new, sha=record.sha256, manual=manual, nonce=secrets.token_hex(16))
            write(self.request, plan)
            move(source, self.helper)
            move(candidate, self.candidate)
            return plan

    def cleanup(self):
        if self.journal.exists() or not self.request.exists():
            return
        plan = read(self.request)
        if self.backup.exists():
            payload_receipt(self.app, expected=plan["new"])
            discard_tree(self.backup, plan["old"]["hashes"])
        for folder in (self.candidate, self.helper):
            if folder.exists():
                discard_tree(folder, plan["new"]["hashes"])
        self.request.unlink()

    def verify(self, feed, plan):
        record = feed.ready(manual=plan["manual"])
        require(record is not None and record.sha256 == plan["sha"])
        require(record.build == number(plan["new"]["release"]["version"]))
        require(signed_receipt(record) == plan["new"])
        require(self.install.registered() == plan["old"]["release"]["version"])
        require(feed.current == number(plan["old"]["release"]["version"]))
        payload_receipt(self.app, expected=plan["old"])
        payload_receipt(self.helper, expected=plan["new"])
        payload_receipt(self.candidate, expected=plan["new"])

    def apply(self, plan):
        """Caller already owns the updater lock and has waited for the previous process."""
        require(not self.journal.exists() and not self.backup.exists())
        plan = dict(plan, profile=snapshot(self.install.profile), phase="prepared")
        write(self.journal, plan)
        trial = None
        try:
            self.install.probe_launcher(self.candidate, plan)
            self.install.recovery(True)
            move(self.app, self.backup)
            move(self.candidate, self.app)
            payload_receipt(self.app, expected=plan["new"])
            self.install.register(plan["new"]["release"]["version"])
            write(self.journal, dict(plan, phase="trial"))
            trial = self.install.trial(plan)
            require(snapshot(self.install.profile) == plan["profile"] and trial.poll() is None)
            write(self.journal, dict(plan, phase="committed"))
        except Exception:
            if trial is not None:
                stop_trial(trial)
            # A trial owns the app mutex itself. Regain both locks after it
            # exits before moving either directory or restoring private data.
            self.install.reacquire_lock()
            self.rollback(plan)
            return False
        # The trial can now admit authenticated work. Never roll back an
        # already committed app because later housekeeping failed.
        self.finish(plan)
        return True

    def rollback(self, plan):
        if self.backup.exists():
            payload_receipt(self.backup, expected=plan["old"])
            if self.app.exists():
                require(not self.candidate.exists())
                move(self.app, self.candidate)
            move(self.backup, self.app)
        payload_receipt(self.app, expected=plan["old"])
        version = plan["old"]["release"]["version"]
        if self.install.registered() != version:
            self.install.register(version)
        restore(self.install.profile, plan["profile"])
        with suppress(OSError, ValueError):
            write(self.failure, plan["sha"])
        with suppress(OSError, ValueError):
            self.install.recovery(False)
        self.journal.unlink()
        self.install.restart(plan["minimized"])

    def finish(self, plan):
        write(self.root / "committed.json", plan["nonce"])
        with suppress(OSError, ValueError):
            self.install.recovery(False)
        self.journal.unlink()
        # Cleanup is best effort. The matching request lets the next check
        # resume deletion without blocking app startup or uninstall.
        with suppress(OSError, ValueError):
            self.failure.unlink(missing_ok=True)
            if self.backup.exists():
                discard_tree(self.backup, plan["old"]["hashes"])

    def recover(self):
        plan = read(self.journal)
        payload_receipt(self.helper, expected=plan["new"])
        if plan["phase"] == "committed":
            payload_receipt(self.app, expected=plan["new"])
            self.finish(plan)
            self.install.restart(plan["minimized"])
        else:
            self.rollback(plan)


def installed_feed(profile):
    if (os.name != "nt" or not isinstance(profile, Path)
            or profile != Path(os.environ["LOCALAPPDATA"]) / "PolyformSlicer Companion"
            or HERE != Path(os.environ["LOCALAPPDATA"]) / "Programs" / PRODUCT):
        return None
    try:
        install = WindowsInstall()
        if (install.app == HERE and install.profile == profile and
                install.registered() == identity()["version"]):
            return UpdateFeed(install.root, "windows-x64", number(identity()["version"]))
    except Exception:
        pass
    return None


def run_helper(recover=False):
    """Only a prepared helper in the account's protected update directory can run."""
    install = WindowsInstall()
    tx = Transaction(install)
    require(HERE == tx.helper)
    with vault.instance(update=True) as first:
        if not first:
            return 1
        if recover:
            with ExitStack() as locks:
                if not locks.enter_context(vault.app_instance(wait=60000)) or not tx.journal.exists():
                    return 1
                install.release_lock = locks.close
                tx.recover()
            return 0
        plan = read(tx.request)
        feed = UpdateFeed(tx.root, "windows-x64", number(plan["old"]["release"]["version"]))
        tx.verify(feed, plan)
        write(tx.root / "ready.json", plan["nonce"])
        # A closed window cannot imply consent. Wait for the exact handoff,
        # then for both the SID lock and the old interpreter's loaded images.
        deadline = time.monotonic() + 60
        while not (tx.root / "handoff.json").exists():
            if (tx.root / "cancel.json").exists() or time.monotonic() >= deadline:
                return 1
            time.sleep(.1)
        handoff = read(tx.root / "handoff.json")
        require(handoff["nonce"] == plan["nonce"])
        with ExitStack() as locks:
            if not locks.enter_context(vault.app_instance(wait=60000)):
                return 1
            released = False

            def release_lock():
                nonlocal released
                locks.close()
                released = True

            def reacquire_lock():
                nonlocal released
                if released:
                    require(locks.enter_context(vault.app_instance(wait=60000)))
                    released = False

            install.release_lock = release_lock
            install.reacquire_lock = reacquire_lock
            try:
                import win32api
                import win32event
                try:
                    parent = win32api.OpenProcess(0x100000, False, handoff["pid"])
                except Exception as error:
                    if getattr(error, "winerror", None) != 87:
                        raise
                else:
                    try:
                        require(win32event.WaitForSingleObject(parent, 20000) == 0)
                    finally:
                        parent.Close()
                with feed.activation():
                    tx.verify(feed, plan)
                    tx.apply(dict(plan, minimized=handoff["minimized"]))
            except Exception:
                # A denied lock, newly expired offer or unwritable journal can
                # fail before the first rename. Never start an unverified tree.
                if not tx.journal.exists() and not tx.backup.exists() and not released:
                    payload_receipt(tx.app, expected=plan["old"])
                    install.restart(handoff["minimized"])
                return 1
        return 0


def launcher_probe():
    tx = Transaction(WindowsInstall())
    plan = read(tx.journal)
    expected = {"prepared": tx.candidate, "trial": tx.app}.get(plan["phase"])
    require(HERE == expected and plan["new"]["release"] == identity())
    write(tx.root / "launcher.json", [plan["nonce"], HERE.name])
    return 0


def trial_window(window, nonce):
    """Keep UI and external request admission closed until the supervisor commits."""
    tx = Transaction(WindowsInstall())
    plan = read(tx.journal)
    require(plan["nonce"] == nonce and plan["phase"] == "trial" and tx.app == HERE)
    require(identity() == plan["new"]["release"] and snapshot(tx.install.profile) == plan["profile"])
    host = window.host
    if host.identity and host.identity.get("printer") and not window.settings.get("paused"):
        require(host.trial_ready.wait(20) and host.controller_healthy(host.identity, expected_release=identity()))
    window.root.update_idletasks()
    write(tx.root / "healthy.json", [nonce, os.getpid()])
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        marker = tx.root / "committed.json"
        try:
            journal = read(tx.journal)
            committed = journal["nonce"] == nonce and journal["phase"] == "committed"
        except FileNotFoundError:
            committed = marker.exists() and read(marker) == nonce
        if committed:
            host.trial = False
            if plan["minimized"]:
                window.root.iconify()
            else:
                window.root.deiconify()
            return
        time.sleep(.1)
    raise TimeoutError("update was not committed")


def schedule_check(feed, manual):
    status = feed.check(manual=manual)
    if status != "ready":
        if status == "current" and isinstance(feed.root, Path) and (feed.root / "request.json").exists():
            Transaction(WindowsInstall()).cleanup()
        return status, None
    plan = Transaction(WindowsInstall()).prepare(feed, manual)
    return ("ready", plan) if plan else ("rollback", None)


def launch_helper(feed, plan):
    tx = Transaction(WindowsInstall())
    require(read(tx.request) == plan)
    tx.verify(feed, plan)
    for name in ("ready.json", "handoff.json", "cancel.json"):
        (tx.root / name).unlink(missing_ok=True)
    process = subprocess.Popen(helper_command(tx.helper, "--apply-update"), cwd=tx.helper)
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline and process.poll() is None:
        ready = tx.root / "ready.json"
        if ready.exists() and read(ready) == plan["nonce"]:
            return process
        time.sleep(.15)
    raise TimeoutError("update helper not ready")


def handoff(feed, host, plan, process, minimized):
    require(process.poll() is None)
    require(plan["manual"] or feed.automatic())
    if not host.stop():
        raise RuntimeError("host is still busy")
    require(process.poll() is None)
    write(feed.root / "handoff.json", dict(nonce=plan["nonce"], pid=os.getpid(), minimized=minimized))


def startup_pending():
    """Only the verified helper can resolve interrupted directory swaps."""
    if os.name != "nt":
        return False
    journal = Path(os.environ["LOCALAPPDATA"]) / "PolyformSlicer Companion/updates/transaction.json"
    if not journal.exists():
        return False
    tx = Transaction(WindowsInstall())
    plan = read(tx.journal)
    payload_receipt(tx.helper, expected=plan["new"])
    subprocess.Popen(helper_command(tx.helper, "--recover-update"), cwd=tx.helper)
    return True
