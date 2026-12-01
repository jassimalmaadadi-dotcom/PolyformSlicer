"""Offline storage-budget qualification; no Studio, account or printer access."""
import errno
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock
import uuid

from controller.server.archive import MAX_ARTIFACT
from controller.server.service import ControllerError, ControllerService, utc
from controller.server.storage import (DEFAULT_STORAGE_BUDGET, DEFAULT_FREE_SPACE_RESERVE, LOCK_NAME,
                                       StorageBudget, StorageError)
from controller.server.supervised_server import load_worker_config
from controller.server.supervisor import SupervisorError, WorkerProcess, WorkerSupervisor
import test_controller
from test_preparation import StageWorker
from test_controller import package


class StorageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.stage = self.root / "stages"
        self.stage.mkdir(mode=0o700)
        self.controller_id = str(uuid.uuid4())
        self.service = ControllerService(self.root / "state", self.controller_id, stage_root=self.stage,
                                         free_space_reserve_bytes=0)
        self.addCleanup(lambda: self.service.close())
        self.payload = package()

    def budget(self, count, reserve=0):
        self.service.storage = StorageBudget(self.service.artifacts.resolve(), self.stage,
                                             storage_budget_bytes=count, free_space_reserve_bytes=reserve)

    def retained(self, name, data=b"retained", mode=0o600):
        target = self.stage / name
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        target.write_bytes(data)
        target.chmod(mode)
        return target

    def upload(self, artifact_id=None, source=None):
        return self.service.upload(artifact_id or str(uuid.uuid4()), hashlib.sha256(self.payload).hexdigest(),
                                   len(self.payload), source or io.BytesIO(self.payload))

    def assertCode(self, code, operation, exception=ControllerError):
        with self.assertRaises(exception) as caught:
            operation()
        self.assertEqual(caught.exception.code, code)

    def assertNoIncoming(self):
        self.assertEqual(list(self.service.artifacts.glob(".incoming-*")), [])

    def test_combined_artifact_partial_failed_copy_and_capture_bytes(self):
        retained = [self.retained("attempt-a/stage.gcode.3mf", b"stage", 0o400),
                    self.retained("attempt-b/.partial-copy", b"failed-copy"),
                    self.retained("attempt-b/diagnostic.png", b"capture")]
        used = sum(path.stat().st_size for path in retained)
        self.budget(used + len(self.payload))
        self.assertTrue(self.upload()[1])
        self.assertCode("storage_limit", self.upload)
        self.assertEqual([path.read_bytes() for path in retained], [b"stage", b"failed-copy", b"capture"])
        self.assertNoIncoming()

    def test_restart_rescans_unindexed_partial_and_keeps_attempt(self):
        artifact, _ = self.upload()
        partial = self.retained("old-attempt/.partial", b"unfinished")
        size = len(self.payload) + partial.stat().st_size
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, stage_root=self.stage,
                                         storage_budget_bytes=size, free_space_reserve_bytes=0)
        self.assertCode("storage_limit", self.upload)
        self.assertEqual(partial.read_bytes(), b"unfinished")
        self.assertEqual(len(list(self.service.artifacts.glob("*.3mf"))), 1)
        self.assertEqual(self.service.db.execute("SELECT id FROM artifacts").fetchone()[0], artifact["artifact_id"])

    def test_overbudget_restart_keeps_uncertain_job_readable_and_read_only_inspection_available(self):
        artifact, _ = self.upload()
        target = self.retained("old-attempt/stage.gcode.3mf", self.payload, 0o400)
        self.service.worker_update("synthetic-worker", {"prepare_print": True},
                                   {"id": "synthetic-printer", "name": "Synthetic", "state": "unknown",
                                    "observed_at": utc(self.service.wall()), "cloud_connected": None})
        body = {"id": str(uuid.uuid4()), "controller_id": self.controller_id, "session_id": self.service.session_id,
                "kind": "prepare_print", "printer_id": "synthetic-printer", "artifact_id": artifact["artifact_id"],
                "parameters": {"plate_index": 1, "artifact_sha256": artifact["sha256"],
                               "artifact_byte_count": artifact["byte_count"]}}
        job, _ = self.service.submit(json.dumps(body).encode())
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        self.service.complete(job["id"], claim["claim_token"], "uncertain")
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, stage_root=self.stage,
                                         storage_budget_bytes=1, free_space_reserve_bytes=0)
        self.assertEqual(self.service.get_job(job["id"])["state"], "uncertain")
        self.assertFalse(self.service.status()["capabilities"]["prepare_print"])
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertCode("storage_limit", self.upload)
        self.service.configure_preparation_reconciliation("synthetic-worker", "synthetic-printer")
        reconciliation = {"controller_id": self.controller_id, "session_id": self.service.session_id,
                          "printer_id": "synthetic-printer"}
        inspected, pending = self.service.request_reconciliation(job["id"], json.dumps(reconciliation).encode())
        self.assertTrue(pending)
        self.assertEqual(inspected["state"], "uncertain")
        with self.service.storage.reservation(0):
            self.assertIsNotNone(self.service.claim_reconciliation("synthetic-worker"))
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertEqual(target.read_bytes(), self.payload)

    def test_duplicate_upload_needs_space_for_its_temporary(self):
        self.budget(2 * len(self.payload) - 1)
        artifact, _ = self.upload()
        self.assertCode("storage_limit", lambda: self.upload(artifact["artifact_id"]))
        self.assertNoIncoming()

    def test_free_space_reserve_and_allocation_exact_boundary(self):
        self.budget(2 * len(self.payload), reserve=100)
        filesystem = types.SimpleNamespace(f_bavail=100 + len(self.payload) - 1, f_frsize=1)
        with mock.patch("controller.server.storage.os.fstatvfs", return_value=filesystem):
            self.assertCode("storage_free_space_reserve", self.upload)
        self.assertNoIncoming()
        filesystem.f_bavail += 1
        with mock.patch("controller.server.storage.os.fstatvfs", return_value=filesystem):
            self.assertTrue(self.upload()[1])

    def test_disk_full_during_fsync_keeps_old_attempt_and_cleans_only_new_temporary(self):
        old = self.retained("unresolved/stage.gcode.3mf", b"old", 0o400)
        with mock.patch("controller.server.service.os.fsync", side_effect=OSError(errno.ENOSPC, "private detail")):
            self.assertCode("storage_unavailable", self.upload)
        self.assertEqual(old.read_bytes(), b"old")
        self.assertNoIncoming()
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM artifacts").fetchone()[0], 0)
        self.assertTrue(self.upload()[1])  # lock is released after failure

    def test_incomplete_upload_releases_reservation_without_deleting_retained_stage(self):
        old = self.retained("uncertain/stage.gcode.3mf", b"old", 0o400)
        self.budget(len(self.payload) + 3)
        self.assertCode("incomplete_upload", lambda: self.upload(source=io.BytesIO(self.payload[:-1])))
        self.assertNoIncoming()
        self.assertEqual(old.read_bytes(), b"old")
        self.assertTrue(self.upload()[1])

    def test_upload_holds_lock_through_fsync_and_admission(self):
        peer = StorageBudget(self.service.artifacts.resolve(), self.stage, free_space_reserve_bytes=0)
        original_fsync = os.fsync
        observations = []
        def verify_locked(fd):
            with self.assertRaises(StorageError) as caught:
                with peer.reservation(1):
                    self.fail("another writer obtained the lock during fsync")
            observations.append(caught.exception.code)
            original_fsync(fd)
        with mock.patch("controller.server.service.os.fsync", side_effect=verify_locked):
            self.assertTrue(self.upload()[1])
        self.assertEqual(observations, ["storage_busy", "storage_busy"])

    def test_concurrent_upload_and_worker_allocation_cannot_oversubscribe(self):
        self.budget(len(self.payload) * 2 - 1)
        peer = StorageBudget(self.service.artifacts.resolve(), self.stage,
                             storage_budget_bytes=len(self.payload) * 2 - 1, free_space_reserve_bytes=0)
        entered, release = threading.Event(), threading.Event()
        payload = self.payload
        class PausedSource(io.BytesIO):
            def read(self, count):
                entered.set()
                if not release.wait(3):
                    raise TimeoutError()
                return super().read(count)
        results = []
        def run_upload():
            try:
                results.append(self.upload(source=PausedSource(payload)))
            except Exception as error:
                results.append(error)
        thread = threading.Thread(target=run_upload)
        thread.start()
        try:
            self.assertTrue(entered.wait(3))
            self.assertCode("storage_busy", lambda: self._reserve(peer, len(payload)), StorageError)
        finally:
            release.set()
            thread.join(3)
        self.assertFalse(thread.is_alive())
        self.assertEqual(len(results), 1)
        self.assertIsInstance(results[0], tuple)
        self.assertCode("storage_limit", lambda: self._reserve(peer, len(payload)), StorageError)

    @staticmethod
    def _reserve(budget, count):
        with budget.reservation(count):
            pass

    def test_cross_process_flock_serializes_partial_stage_writer(self):
        self.budget(len(self.payload))
        code = """import fcntl,os,sys
root=sys.argv[1]
fd=os.open(root+'/.storage-budget.lock',os.O_RDWR|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_CLOEXEC)
fcntl.flock(fd,fcntl.LOCK_EX)
copy=os.open(root+'/.failed-worker-copy',os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
os.write(copy,b'partial');os.fsync(copy);os.close(copy)
print('locked',flush=True)
sys.stdin.readline()
os.close(fd)
"""
        child = subprocess.Popen([sys.executable, "-B", "-c", code, str(self.stage)], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            self.assertEqual(child.stdout.readline().strip(), "locked")
            self.assertCode("storage_busy", self.upload)
            self.assertNoIncoming()
        finally:
            child.communicate("release\n", timeout=3)
        self.assertEqual(child.returncode, 0)
        self.assertCode("storage_limit", self.upload)
        self.assertEqual((self.stage / ".failed-worker-copy").read_bytes(), b"partial")

    def test_untrusted_file_modes_symlinks_special_files_and_hardlinks_fail_closed(self):
        bad = self.stage / "unsafe"
        external = self.root / "external"
        external.write_bytes(b"unrelated")
        external.chmod(0o600)
        for kind in ("mode", "symlink", "fifo", "hardlink"):
            with self.subTest(kind=kind):
                if kind == "mode":
                    bad.write_bytes(b"data")
                    bad.chmod(0o644)
                elif kind == "symlink":
                    bad.symlink_to(external)
                elif kind == "fifo":
                    os.mkfifo(bad, 0o600)
                else:
                    os.link(external, bad)
                try:
                    self.assertCode("unsafe_storage_location", self.upload)
                finally:
                    bad.unlink()
        self.assertEqual(external.read_bytes(), b"unrelated")
        self.assertNoIncoming()

    def test_configured_preparation_rejects_old_artifact_commit_aliases(self):
        self.upload()
        target = next(self.service.artifacts.glob("*.3mf"))
        alias = self.service.artifacts / (".incoming-" + str(uuid.uuid4()))
        os.link(target, alias)
        self.assertCode("unsafe_storage_location", self.upload)
        self.assertCode("unsafe_storage_location", lambda: StorageBudget(self.service.artifacts.resolve(), self.stage), StorageError)
        self.assertEqual(target.read_bytes(), self.payload)
        self.assertEqual(alias.read_bytes(), self.payload)

    def test_worker_storage_rejection_is_failed_only_before_possible_open(self):
        artifact, _ = self.upload()
        self.now = self.service.wall()
        worker = StageWorker(self)
        original_request = worker.request
        rejection = {}
        def request(command, **arguments):
            if command == "stagePackage":
                worker.calls.append((command, arguments))
                self.assertEqual(self.service.get_job(arguments["request_id"])["state"], "running")
                return {"ok": False, **rejection}
            return original_request(command, **arguments)
        worker.request = request
        supervisor = WorkerSupervisor(self.service, worker, printer_id="synthetic-id", printer_label="Synthetic printer",
                                      qualified_commands=("refresh_status", "prepare_print"))
        for code in ("storageBudgetExceeded", "insufficientStorageSpace", "storageBudgetBusy"):
            for state, expected in (("failed", "failed"), ("uncertain", "uncertain")):
                with self.subTest(code=code, state=state):
                    rejection.update(error=code, state=state)
                    supervisor.refresh()
                    raw = json.dumps({"id": str(uuid.uuid4()), "controller_id": self.controller_id,
                        "session_id": self.service.session_id, "kind": "prepare_print", "printer_id": "synthetic-id",
                        "artifact_id": artifact["artifact_id"], "parameters": {"plate_index": 1,
                        "artifact_sha256": artifact["sha256"], "artifact_byte_count": artifact["byte_count"]}}).encode()
                    job, _ = self.service.submit(raw)
                    self.assertEqual(supervisor.run_next()["state"], expected)
                    self.assertIsNone(supervisor.run_next())
                    self.assertEqual(self.service.get_job(job["id"])["state"], expected)
        self.assertEqual(sum(command == "stagePackage" for command, _ in worker.calls), 6)

    def test_root_symlink_nesting_and_cross_filesystem_are_rejected(self):
        alias = self.root / "alias"
        alias.symlink_to(self.stage)
        self.assertCode("unsafe_storage_location", lambda: StorageBudget(self.service.artifacts.resolve(), alias), StorageError)
        cycle = self.root / "cycle"
        cycle.symlink_to(cycle)
        self.assertCode("storage_unavailable", lambda: StorageBudget(self.service.artifacts.resolve(), cycle), StorageError)
        self.assertCode("invalid_storage_configuration", lambda: StorageBudget(self.stage, self.stage / "nested"), StorageError)
        real_fstat = os.fstat
        stage_inode = self.stage.stat().st_ino
        def different_device(fd):
            info = real_fstat(fd)
            if info.st_ino == stage_inode:
                return types.SimpleNamespace(st_dev=info.st_dev + 1, st_ino=info.st_ino)
            return info
        with mock.patch("controller.server.storage.os.fstat", side_effect=different_device):
            self.assertCode("unsafe_storage_location", self.upload)

    def test_unsafe_lock_modes_symlinks_and_hardlinks_are_rejected(self):
        lock = self.stage / LOCK_NAME
        lock.chmod(0o644)
        self.assertCode("unsafe_storage_location", self.upload)
        lock.chmod(0o600)
        alias = self.root / "lock-alias"
        os.link(lock, alias)
        self.assertCode("unsafe_storage_location", self.upload)
        alias.unlink()
        lock.unlink()
        lock.symlink_to(self.root / "missing")
        self.assertCode("storage_unavailable", self.upload)
        self.assertFalse((self.root / "missing").exists())

    def test_combined_entry_limit_and_depth_fail_closed(self):
        self.retained("capture-1", b"1")
        self.retained("capture-2", b"2")
        with mock.patch("controller.server.storage.MAX_STORAGE_ENTRIES", 2):
            self.assertCode("storage_entry_limit", self.upload)  # two captures plus shared lock
        self.retained("level1/level2/file", b"data")
        with mock.patch("controller.server.storage.MAX_STORAGE_DEPTH", 1):
            self.assertCode("unsafe_storage_location", self.upload)

    def test_sparse_file_over_per_file_limit_fails_before_new_copy(self):
        path = self.retained("oversized-partial", b"")
        with path.open("wb") as output:
            output.truncate(MAX_ARTIFACT + 1)
        self.assertCode("unsafe_storage_location", self.upload)
        self.assertNoIncoming()


class TrustedStorageConfigurationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.app = self.root / "Dummy.app"
        self.app.mkdir()
        self.helper = self.root / "synthetic-worker"
        self.helper.write_text("#!/usr/bin/python3\nimport json,sys\nr=json.loads(sys.stdin.readline())\nprint(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:]))))\n")
        self.helper.chmod(0o700)
        self.digest = hashlib.sha256(self.helper.read_bytes()).hexdigest()
        self.artifacts, self.stage = self.root / "artifacts", self.root / "stages"
        for path in (self.artifacts, self.stage):
            path.mkdir(mode=0o700)
        self.configuration = {"executable": str(self.helper), "application": str(self.app),
                              "executable_sha256": self.digest, "printer_id": "synthetic", "printer_label": "Synthetic"}

    def load(self, updates):
        path = self.root / "worker.json"
        path.write_text(json.dumps({**self.configuration, **updates}))
        path.chmod(0o600)
        return load_worker_config(path)

    def test_original_five_field_config_and_no_stage_argv_are_unchanged(self):
        self.assertEqual(self.load({}), self.configuration)
        worker = WorkerProcess(self.helper, self.app, self.digest)
        self.assertEqual(worker.request("capabilities")["result"]["argv"], ["--application-path", str(self.app)])

    def test_default_limits_and_trusted_overrides_reach_only_worker_argv(self):
        for overrides, budget, reserve in (({}, DEFAULT_STORAGE_BUDGET, DEFAULT_FREE_SPACE_RESERVE),
                                         ({"storage_budget_bytes": 1234, "free_space_reserve_bytes": 10}, 1234, 10)):
            config = self.load({"prepare_print_qualified": True, "stage_root": str(self.stage), **overrides})
            worker = WorkerProcess(config["executable"], config["application"], config["executable_sha256"],
                                   artifact_root=self.artifacts, stage_root=config["stage_root"], **overrides)
            self.assertEqual(worker.request("capabilities")["result"]["argv"],
                             ["--application-path", str(self.app), "--artifact-root", str(self.artifacts),
                              "--stage-root", str(self.stage), "--storage-budget-bytes", str(budget),
                              "--free-space-reserve-bytes", str(reserve)])

    def test_invalid_trusted_limit_types_ranges_and_incomplete_stage_configuration(self):
        for updates in ({"storage_budget_bytes": True}, {"storage_budget_bytes": 0}, {"storage_budget_bytes": 1.0},
                        {"storage_budget_bytes": 1 << 63}, {"free_space_reserve_bytes": -1},
                        {"free_space_reserve_bytes": False}, {"free_space_reserve_bytes": "1"},
                        {"prepare_print_qualified": True}, {"stage_root": str(self.stage)}, {"unexpected": 1}):
            with self.subTest(updates=updates), self.assertRaises(SupervisorError):
                self.load(updates)
        with self.assertRaises(SupervisorError):
            WorkerProcess(self.helper, self.app, self.digest, artifact_root=self.artifacts,
                          stage_root=self.artifacts / "nested")


class StorageHTTPTests(test_controller.HTTPTests):
    test_authentication_health_and_private_error = None
    test_tls_untrusted_certificate_is_rejected = None
    test_lengths_transfer_encoding_and_duplicate_ids = None
    test_https_artifact_and_job_roundtrip = None

    def test_authenticated_uncertain_job_get_survives_restart_below_retained_quota(self):
        self.ready(state="unknown", cloud_connected=None)
        payload = package()
        artifact, _ = self.upload(payload)
        job, _ = self.service.submit(self.body("prepare_print", artifact_id=artifact["artifact_id"],
                                    parameters={"plate_index": 1, "artifact_sha256": artifact["sha256"],
                                                "artifact_byte_count": artifact["byte_count"]}))
        claim = self.service.claim_next("synthetic-worker")
        self.service.mark_running(job["id"], claim["claim_token"])
        self.service.complete(job["id"], claim["claim_token"], "uncertain")
        stage = (self.root / "stages").resolve()
        stage.mkdir(mode=0o700)
        self.service.close()
        self.service = ControllerService(self.root / "state", self.controller_id, stage_root=stage,
                                         storage_budget_bytes=1, free_space_reserve_bytes=0)
        self.server.service = self.service
        route = "/v1/jobs/" + job["id"]
        self.assertEqual(self.request("GET", route, token=False)[0], 401)
        status, body = self.request("GET", route)
        self.assertEqual(status, 200)
        self.assertEqual(body["job"]["state"], "uncertain")
        self.assertFalse(self.request("GET", "/v1/status")[1]["capabilities"]["prepare_print"])
        headers = {"Content-Type": "application/octet-stream", "X-Artifact-SHA256": hashlib.sha256(payload).hexdigest()}
        status, body = self.request("PUT", "/v1/artifacts/" + str(uuid.uuid4()), payload, headers)
        self.assertEqual(status, 507)
        self.assertEqual(body["error"]["code"], "storage_limit")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.service.configure_preparation_reconciliation("synthetic-worker", "synthetic-printer")
        reconcile = json.dumps({"controller_id": self.controller_id, "session_id": self.service.session_id,
                                "printer_id": "synthetic-printer"}).encode()
        status, body = self.request("POST", route + "/reconcile", reconcile, {"Content-Type": "application/json"})
        self.assertEqual(status, 202)
        self.assertEqual(body["job"]["state"], "uncertain")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))


if __name__ == "__main__":
    unittest.main()
