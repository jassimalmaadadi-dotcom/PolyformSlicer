"""Existing ControllerService lock: offline cross-process and ledger isolation."""
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import uuid

from controller.server.service import ControllerError, ControllerService


class ServerInstanceLockTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="studio-instance-lock-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve() / "state"
        self.identity = str(uuid.uuid4())

    def test_second_instance_refused_without_mutating_existing_ledger(self):
        service = ControllerService(self.root, self.identity)
        self.addCleanup(service.close)
        before = (self.root / "jobs.sqlite3").read_bytes()
        with self.assertRaisesRegex(ControllerError, "controller_already_running"):
            ControllerService(self.root, self.identity)
        self.assertEqual(before, (self.root / "jobs.sqlite3").read_bytes())
        self.assertEqual(service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)

    def test_closed_service_releases_existing_lock_without_replacing_file(self):
        service = ControllerService(self.root, self.identity)
        lock = self.root / ".controller.lock"
        inode = lock.stat().st_ino
        service.close()
        replacement = ControllerService(self.root, self.identity)
        self.addCleanup(replacement.close)
        self.assertEqual(lock.stat().st_ino, inode)
        self.assertEqual(lock.read_bytes(), b"")

    def test_other_process_existing_lock_blocks_before_database_creation(self):
        self.root.mkdir(mode=0o700)
        code = "import os,sys,fcntl; f=os.open(sys.argv[1],os.O_CREAT|os.O_RDWR,0o600); fcntl.flock(f,fcntl.LOCK_EX); print('ready',flush=True); sys.stdin.read()"
        child = subprocess.Popen([sys.executable, "-B", "-c", code, str(self.root / ".controller.lock")],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            self.assertEqual(child.stdout.readline().strip(), "ready")
            with self.assertRaisesRegex(ControllerError, "controller_already_running"):
                ControllerService(self.root, self.identity)
            self.assertFalse((self.root / "jobs.sqlite3").exists())
            child.communicate(timeout=3)
            service = ControllerService(self.root, self.identity)
            service.close()
        finally:
            if child.poll() is None:
                child.terminate(); child.communicate(timeout=3)

    def test_lock_is_not_inherited_by_worker_subprocesses(self):
        service = ControllerService(self.root, self.identity)
        self.addCleanup(service.close)
        self.assertFalse(os.get_inheritable(service.lock_fd))

    def test_existing_uncertain_record_survives_reopen_and_is_not_queued(self):
        service = ControllerService(self.root, self.identity)
        columns = [row[1] for row in service.db.execute("PRAGMA table_info(jobs)")]
        # Exact synthetic durable row; no call to submit/claim/worker/print.
        values = dict(id=str(uuid.uuid4()), body_sha="0"*64, kind="print", printer="synthetic",
                      parameters="{}", artifact=None, state="uncertain", created=1.0, expires=2.0,
                      updated=1.0, result=None, error="retained")
        service.db.execute("INSERT INTO jobs (" + ",".join(columns) + ") VALUES (" + ",".join("?" for _ in columns) + ")", [values[k] for k in columns])
        before = tuple(service.db.execute("SELECT * FROM jobs").fetchone())
        service.close()
        replacement = ControllerService(self.root, self.identity)
        self.addCleanup(replacement.close)
        self.assertEqual(tuple(replacement.db.execute("SELECT * FROM jobs").fetchone()), before)
        self.assertTrue(replacement.startup_navigation_blocked())


if __name__ == "__main__":
    unittest.main()
