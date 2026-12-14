"""Exercise the Windows updater using offline releases, private bytes and synthetic activity."""
import csv
import hashlib
import io
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import zipfile

from controller.update_feed import Update
from controller.windows import updater, update_activity as activity, update_package, verify_previous
from controller.windows.update_package import (BUILD, PRODUCT, MANIFEST, UNINSTALL, extract_update, number,
                                               payload_receipt, read_payload)
from controller.windows.verify_previous import digest


def release(folder, version):
    folder.mkdir()
    files = {}
    for name in (PRODUCT + ".exe", "launch.pyw", "runtime/python.exe", "runtime/pythonw.exe", version + ".txt"):
        path = folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes((name + version).encode())
        files[name] = digest(path)
    value = dict(build_id=hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest(),
                 version=f"v0.1 Beta ({version})", remote_protocol=3, data_write=1, data_read_min=1,
                 data_read_max=1, client_min=1, client_max=2)
    (folder / BUILD).parent.mkdir()
    (folder / BUILD).write_text(json.dumps(value))
    files[BUILD] = digest(folder / BUILD)
    with (folder / MANIFEST).open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(("Path", "SHA-256"))
        writer.writerows(files.items())
    (folder / UNINSTALL).write_bytes(b"uninstall " + version.encode())
    return value


def archive(folder, output, *, include_uninstaller=True):
    with zipfile.ZipFile(output, "w") as package:
        for path in folder.rglob("*"):
            if path.is_file() and (include_uninstaller or path.name != UNINSTALL):
                package.write(path, PRODUCT + "/" + path.relative_to(folder).as_posix())
    return Update(number(payload_receipt(folder)["release"]["version"]), output, digest(output))


class FakeInstall:
    def __init__(self, directory):
        self.profile = directory / "profile"
        self.root = self.profile / "updates"
        self.root.mkdir(parents=True)
        self.app = directory / PRODUCT
        self.version = release(self.app, "124.75")["version"]
        self.login = '"original launcher" --startup'
        self.shortcut = b"original shortcut"
        self.armed = False
        self.probe_launcher = Mock()
        self.reacquire_lock = Mock()
        self.restarts = []
        for key in updater.PROFILE[:-1]:
            (self.profile / (key + ".dpapi")).write_bytes(b"encrypted fixture " + key.encode())

    def registered(self):
        return self.version

    def register(self, version):
        self.version = version

    def recovery(self, armed):
        self.armed = armed

    def restart(self, minimized):
        self.restarts.append((self.version, minimized))

    def trial(self, plan):
        self.restarts.append((self.version, plan["minimized"]))
        return Mock(poll=lambda: None)


class TransactionTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(directory).resolve()
        if os.name == "nt":
            self.root = updater.vault.secure_directory(self.root / "fixture", create=True, protected=True)
        self.enterContext(patch.object(updater.vault, "file_info", lambda path: path.lstat()))
        self.enterContext(patch.object(updater.vault, "write_private", lambda path, data: path.write_bytes(data)))
        self.install = FakeInstall(self.root)
        self.tx = updater.Transaction(self.install)
        self.profile = updater.snapshot(self.install.profile)
        self.feed = Mock(current="124.75")
        self.feed.check.return_value = "ready"
        self.next_build("124.76")

    def next_build(self, build):
        self.folder = self.root / build
        release(self.folder, build)
        self.offer = archive(self.folder, self.root / (build + ".zip"))
        self.feed.ready.return_value = self.offer

    def stage(self):
        plan = self.tx.prepare(self.feed, False)
        self.tx.verify(self.feed, plan)
        return dict(plan, minimized=True)

    def intact(self, build):
        self.assertEqual(number(self.install.registered()), build)
        self.assertEqual(number(payload_receipt(self.install.app)["release"]["version"]), build)
        self.assertEqual(updater.snapshot(self.install.profile), self.profile)
        self.assertEqual(self.install.login, '"original launcher" --startup')
        self.assertEqual(self.install.shortcut, b"original shortcut")
        self.assertFalse(self.install.armed)
        self.assertFalse(self.tx.journal.exists())
        self.assertFalse(self.tx.backup.exists())

    def test_changed_layout_repeat_upgrade_preserves_private_records_and_replaces_uninstaller(self):
        for build in ("124.76", "124.77"):
            before = self.feed.current
            self.assertTrue(self.tx.apply(self.stage()))
            self.intact(build)
            self.assertEqual((self.install.app / UNINSTALL).read_bytes(), b"uninstall " + build.encode())
            self.assertFalse((self.install.app / (before + ".txt")).exists())
            self.assertTrue((self.install.app / (build + ".txt")).exists())
            self.assertEqual(self.install.restarts[-1], (self.install.version, True))
            self.feed.current = build
            if build == "124.76":
                self.next_build("124.77")
        self.tx.cleanup()
        self.assertFalse(self.tx.helper.exists())

    def test_health_failure_restores_paired_bytes_restarts_old_build_and_prevents_retry_loop(self):
        def failed(_):
            (self.install.profile / "installation.dpapi").write_bytes(b"damaged")
            (self.install.profile / "preferences.dpapi").unlink()
            raise TimeoutError()
        self.install.trial = failed
        self.assertFalse(self.tx.apply(self.stage()))
        self.intact("124.75")
        self.assertEqual(self.install.restarts, [(self.install.version, True)])
        self.assertIsNone(self.tx.prepare(self.feed, False))
        self.assertTrue(self.tx.prepare(self.feed, True)["manual"])

    def test_failed_move_and_registration_each_restart_the_unchanged_previous_app(self):
        plan = self.stage()
        for phase in ("first_move", "second_move", "registration"):
            with self.subTest(phase=phase):
                real = updater.move
                def controlled_move(source, target):
                    if ((phase == "first_move" and target == self.tx.backup)
                            or (phase == "second_move" and source == self.tx.candidate)):
                        raise PermissionError()
                    real(source, target)
                with (patch.object(updater, "move", controlled_move),
                      patch.object(self.install, "register", side_effect=PermissionError())):
                    self.assertFalse(self.tx.apply(plan))
                self.intact("124.75")

    def test_crash_during_swap_or_trial_recovers_previous_app(self):
        plan = self.stage()
        for phase in ("between", "trial"):
            with self.subTest(phase=phase):
                updater.write(self.tx.journal, dict(plan, phase=phase, profile=self.profile))
                updater.move(self.tx.app, self.tx.backup)
                if phase == "trial":
                    updater.move(self.tx.candidate, self.tx.app)
                    self.install.register(plan["new"]["release"]["version"])
                self.tx.recover()
                self.intact("124.75")

    def test_mismatched_receipts_missing_uninstaller_and_tampering_are_rejected(self):
        plan = self.stage()
        self.feed.ready.return_value = None
        with self.assertRaises(ValueError):
            self.tx.verify(self.feed, plan)
        self.feed.ready.return_value = self.offer
        (self.tx.candidate / UNINSTALL).write_bytes(b"unexpected")
        with self.assertRaises(ValueError):
            self.tx.verify(self.feed, plan)
        self.offer.archive.write_bytes(b"changed download")
        with self.assertRaises(ValueError):
            extract_update(self.offer, self.root / "changed", plan["old"]["release"])
        portable = archive(self.folder, self.root / "portable.zip", include_uninstaller=False)
        with self.assertRaises(ValueError):
            extract_update(portable, self.root / "missing", plan["old"]["release"])
        self.intact("124.75")

    def test_version_payload_and_downgrade_checks_are_independent(self):
        current = payload_receipt(self.install.app)["release"]
        for value in ("124.74", "124.75", "124.77"):
            with self.assertRaises(ValueError):
                extract_update(Update(value, self.offer.archive, self.offer.sha256), self.root / value, current)
        with self.assertRaises(ValueError):
            extract_update(self.offer, self.root / "incompatible", dict(current, data_write=2))
        self.intact("124.75")

    def test_unknown_files_or_modified_installation_are_not_replaced(self):
        extra = self.install.app / "unrelated"
        extra.write_text("keep me")
        with self.assertRaises(ValueError):
            self.tx.prepare(self.feed, False)
        self.assertEqual(extra.read_text(), "keep me")
        extra.unlink()
        self.intact("124.75")

    def test_archive_path_traversal_drive_links_and_case_collisions_fail_closed(self):
        for name in ("../outside", "CON", "name:stream", "a./x", "c:/a", "a\\b", "A.txt", "link"):
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w") as package:
                package.writestr(PRODUCT + "/a.txt", b"x")
                entry = zipfile.ZipInfo(PRODUCT + "/" + name)
                if name == "link":
                    entry.external_attr = 0o120777 << 16
                package.writestr(entry, b"target")
            with self.assertRaises(ValueError):
                read_payload(data, self.root / "no-extract")
            self.assertFalse((self.root / "no-extract").exists())

    def test_swap_uninstaller_during_extraction_compared_to_authenticated_archive(self):
        original = update_package.read_payload
        def replace(*args, **kwargs):
            original(*args, **kwargs)
            (args[1] / UNINSTALL).write_bytes(b"substituted before computing a receipt")
        with patch.object(update_package, "read_payload", replace), self.assertRaises(ValueError):
            self.tx.prepare(self.feed, False)
        self.intact("124.75")

    def test_cleanup_sharing_violation_is_resumable_and_never_blocks_admission(self):
        plan = self.stage()
        original = Path.unlink
        removed = []
        def interrupted(path, *args, **kwargs):
            if path.is_relative_to(self.tx.backup):
                if removed:
                    raise PermissionError("sharing violation")
                removed.append(path)
            original(path, *args, **kwargs)
        with patch.object(Path, "unlink", interrupted):
            self.assertTrue(self.tx.apply(plan))
        self.assertEqual(len(removed), 1)
        self.assertFalse(self.tx.journal.exists())
        self.assertTrue(self.tx.backup.exists())
        self.tx.cleanup()
        self.intact("124.76")

    def test_registry_denial_before_swap_never_strands_the_previous_app(self):
        plan = self.stage()
        self.install.recovery = Mock(side_effect=PermissionError("policy"))
        with patch.object(updater, "move") as move:
            self.assertFalse(self.tx.apply(plan))
            move.assert_not_called()
        self.intact("124.75")
        self.assertEqual(self.install.restarts, [(self.install.version, True)])

    def test_resume_setup_on_each_side_of_each_directory_rename(self):
        app = self.install.app
        backup = verify_previous.setup_backup(app, "124.75")
        pins = payload_receipt(app)["hashes"]
        with patch.dict(verify_previous.PUBLISHED, {"124.75": tuple(pins)}):
            self.assertEqual(verify_previous.resume_setup("124.75", app, self.folder), 0)
            app.rename(backup)
            self.assertEqual(verify_previous.resume_setup("124.75", app, self.folder), 0)
            self.intact("124.75")
            app.rename(backup)
            release(app, "124.76")
            self.assertEqual(verify_previous.resume_setup("124.75", app, self.folder), 2)
            (app / UNINSTALL).write_bytes(b"different")
            self.assertEqual(verify_previous.resume_setup("124.75", app, self.folder), 1)
            self.assertEqual(payload_receipt(backup)["hashes"], pins)

    def test_preparation_interruption_can_be_retried_from_either_phase(self):
        for target in ("extract", "copy"):
            with self.subTest(phase=target):
                operation = ("controller.windows.updater.extract_update" if target == "extract"
                             else "controller.windows.updater.shutil.copytree")
                with patch(operation, side_effect=InterruptedError()), self.assertRaises(InterruptedError):
                    self.tx.prepare(self.feed, False)
                self.intact("124.75")
                self.assertFalse(self.tx.helper.exists())
                self.assertFalse(self.tx.candidate.exists())
        stranded = self.tx.root / "prepare-left-from-crash"
        stranded.mkdir()
        self.assertTrue(self.tx.apply(self.stage()))
        self.intact("124.76")
        self.assertTrue(stranded.exists())

    def test_broken_launcher_or_missing_nonce_is_not_a_successful_trial(self):
        plan = self.stage()
        self.install.probe_launcher = lambda folder, value: updater.WindowsInstall.probe_launcher(self.install, folder, value)
        self.install.trial = Mock()
        self.install.release_lock = Mock()
        with (patch.object(updater.subprocess, "run") as probe, patch.object(updater.subprocess, "Popen") as start):
            self.assertFalse(self.tx.apply(plan))
            self.assertEqual(probe.call_args.args[0], [str(self.tx.candidate / updater.LAUNCHER), "--update-probe"])
            self.install.trial.assert_not_called()
            start.assert_not_called()
        self.intact("124.75")

    def test_rollback_waits_for_exclusivity_after_a_failed_trial(self):
        plan = self.stage()
        self.install.trial = Mock(side_effect=TimeoutError("trial"))
        self.install.reacquire_lock.side_effect = PermissionError("competing app")
        with self.assertRaises(PermissionError):
            self.tx.apply(plan)
        self.assertTrue(self.tx.backup.exists() and self.tx.journal.exists())
        self.assertFalse(self.install.restarts)
        self.assertEqual(self.install.registered(), plan["new"]["release"]["version"])
        self.tx.recover()
        self.intact("124.75")

    def test_setup_cleanup_is_resumable_and_cannot_block_next_upgrade(self):
        old = self.install.app
        folder = verify_previous.setup_backup(old, "124.75")
        self.assertNotEqual(folder, verify_previous.setup_backup(old, "124.74"))
        pins = payload_receipt(old)["hashes"]
        old.rename(folder)
        (folder / UNINSTALL).unlink()
        with patch.dict(verify_previous.PUBLISHED, {"124.75": tuple(pins)}):
            unexpected = folder / "unknown.txt"
            unexpected.touch()
            with self.assertRaises(ValueError):
                verify_previous.collect_previous(old, "124.75")
            self.assertTrue(unexpected.exists())
            unexpected.unlink()
            verify_previous.collect_previous(old, "124.75")
            self.assertFalse(folder.exists())

    def test_no_service_operations_for_disabled_current_or_untrusted_offers(self):
        with patch.object(updater, "WindowsInstall") as platform:
            for result in ("disabled", "current", "unavailable"):
                self.feed.check.return_value = result
                self.assertEqual(updater.schedule_check(self.feed, False), (result, None))
            platform.assert_not_called()


class IdleTests(unittest.TestCase):
    def setUp(self):
        raw = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(raw).resolve()
        if os.name == "nt":
            from controller.windows.vault import secure_directory
            self.root = secure_directory(self.root / "fixture", create=True, protected=True)
        (self.root / "artifacts").mkdir()
        self.make(self.root)

    @staticmethod
    def make(folder):
        for filename, schema in (
                ("jobs", "jobs(id, kind, state)"),
                ("lan-prints", "lan_print_jobs(job_id, state, acknowledged, updated_at)"),
                ("printer-storage", "printer_storage_operations(state, acknowledged)"),
                ("artifact-transfers", "artifact_transfers(state, touched)")):
            path = folder / (filename + ".sqlite3")
            db = sqlite3.connect(path)
            db.execute("CREATE TABLE " + schema)
            db.close()
            if os.name != "nt":
                path.chmod(0o600)

    def test_request_and_relay_gate_fences_new_work_without_cancelling_existing_work(self):
        gate = activity.ActivityGate()
        self.assertTrue(gate.enter())
        self.assertTrue(gate.enter())
        self.assertFalse(gate.freeze())
        gate.leave()
        self.assertFalse(gate.freeze())
        gate.leave()
        self.assertTrue(gate.freeze())
        self.assertFalse(gate.enter())
        gate.thaw()
        self.assertTrue(gate.enter())

    def test_inflight_unconfirmed_storage_chunk_and_terminal_evidence_including_live_wal(self):
        self.assertTrue(activity.ledgers_idle(self.root))
        for filename, table, values in (
                ("jobs", "jobs", "1,'print','uncertain'"),
                ("jobs", "jobs", "1,'print','awaiting_execution'"),
                ("lan-prints", "lan_print_jobs", "1,'uploading',0,1"),
                ("lan-prints", "lan_print_jobs", "1,'sent',0,1"),
                ("lan-prints", "lan_print_jobs", "1,'unconfirmed',0,1"),
                ("lan-prints", "lan_print_jobs", "1,'printing',0,10"),
                ("printer-storage", "printer_storage_operations", "'running',0"),
                ("printer-storage", "printer_storage_operations", "'uncertain',0"),
                ("artifact-transfers", "artifact_transfers", f"'uploading',{time.time()}")):
            with self.subTest(values=values):
                db = sqlite3.connect(self.root / (filename + ".sqlite3"), isolation_level=None)
                db.execute("PRAGMA journal_mode=WAL")
                db.execute(f"INSERT INTO {table} VALUES ({values})")
                self.assertFalse(activity.ledgers_idle(self.root, last_terminal=10))
                if "printing" in values:
                    self.assertTrue(activity.ledgers_idle(self.root, last_terminal=11))
                db.execute(f"DELETE FROM {table}")
                db.close()
        (self.root / "artifacts/.incoming-transfer").touch()
        self.assertFalse(activity.ledgers_idle(self.root))

    def test_secondary_print_requires_its_own_terminal_observation(self):
        child = self.root / ("printer-" + "a" * 64)
        child.mkdir(mode=0o700)
        (child / "artifacts").mkdir()
        self.make(child)
        db = sqlite3.connect(child / "lan-prints.sqlite3", isolation_level=None)
        db.execute("INSERT INTO lan_print_jobs VALUES(1,'printing',0,5)")
        db.execute("CREATE TABLE secondary_print_terminal(job_id, observed_at)")
        self.assertFalse(activity.ledgers_idle(self.root))
        db.execute("INSERT INTO secondary_print_terminal VALUES(1,6)")
        db.close()
        self.assertTrue(activity.ledgers_idle(self.root))

    def test_unknown_paused_or_stale_reports_and_active_traffic_defer_without_stopping(self):
        host = Mock(lock=threading.RLock(), activity=activity.ActivityGate(), identity={"printer": 1, "activation": 1})
        host.vault.read.return_value = None
        host.ready.is_set.return_value = True
        host.cancel.is_set.return_value = False
        service = host.service
        service.root = self.root
        service.printer_fleet.primary = {"id": "a" * 64}
        service.printer_contexts = SimpleNamespace(lock=threading.Lock(), closed=False, children={})
        service.lock = threading.Lock()
        service._native_model_sink.terminal_receipt.received_at = time.time()
        service.fleet_snapshot.return_value = {"printers": [{"state": "idle"}]}
        service.requests = 0
        service.upload_lock.locked.return_value = False
        service.storage.held = 0
        service.lan_print.fence_code.return_value = None
        service.printer_storage.fence_code.return_value = None
        for state in ("printing", "preparing", "paused", "unknown", "offline"):
            service.current_printer_state.return_value = state
            self.assertFalse(activity.reserve_restart(host, paused=False))
            self.assertFalse(host.activity.fenced)
        service.current_printer_state.return_value = "idle"
        host.vault.read.return_value = {"enrollment": "pending"}
        self.assertFalse(activity.reserve_restart(host, paused=False))
        host.vault.read.return_value = None
        service.lan_print.link.ready_generation.return_value = None
        self.assertFalse(activity.reserve_restart(host, paused=False))
        service.lan_print.link.ready_generation.return_value = 1
        self.assertTrue(activity.reserve_restart(host, paused=False))
        self.assertFalse(host.activity.enter())
        host.stop.assert_not_called()
