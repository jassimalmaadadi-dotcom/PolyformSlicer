"""Offline exclusion of update/recovery/retarget: synthetic files and fake services only."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
from controller import fresh_install as f
from controller import fresh_transaction as t
from controller.companion_update import atomic
from controller.tests.test_fresh_retarget import Base, OTHER


class LockTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.private = Path(self.tmp.name).resolve(); self.private.chmod(0o700)
        self.transaction = self.make_transaction()

    def make_transaction(self):
        return t.Transaction(self.private, self.private/'unused-agents', None)

    def child(self, body):
        # -B and the caller's SSD TMPDIR are inherited; no real service implementation runs.
        code = ('import sys\nfrom pathlib import Path\n'
                'from controller.fresh_transaction import Transaction\n'
                'from controller.fresh_install import SetupError\n'
                'p=Path(sys.argv[1]); tx=Transaction(p,p/"unused-agents",None)\n' + body)
        return subprocess.run([sys.executable, '-B', '-c', code, str(self.private)],
                              capture_output=True, timeout=10, check=False)

    def test_nested_lock_keeps_other_instances_out_until_outer_exit(self):
        other = self.make_transaction()
        with self.transaction.exclusive():
            with self.transaction.exclusive():
                with self.assertRaisesRegex(f.SetupError, '^transaction_busy$'):
                    with other.exclusive(): self.fail('contender entered')
            with self.assertRaisesRegex(f.SetupError, '^transaction_busy$'):
                with other.exclusive(): self.fail('outer lock released early')
        with other.exclusive(): pass

    def test_same_instance_cannot_enter_from_a_second_thread(self):
        outcome = []
        def contender():
            try:
                with self.transaction.exclusive(): outcome.append('entered')
            except f.SetupError as error: outcome.append(str(error))
        with self.transaction.exclusive():
            thread = threading.Thread(target=contender); thread.start(); thread.join(5)
            self.assertFalse(thread.is_alive())
        self.assertEqual(outcome, ['transaction_busy'])

    def test_cross_process_lock_survives_atomic_journal_replacement(self):
        with self.transaction.exclusive():
            lock = self.private/t.LOCK; inode = lock.stat().st_ino
            for phase in ('prepared', 'switched'):
                atomic(self.private/t.JOURNAL, f.canonical({'phase': phase}))
                child = self.child('try:\n with tx.exclusive(): sys.exit(91)\n'
                                   'except SetupError as e:\n sys.exit(0 if str(e)=="transaction_busy" else 92)\n')
                self.assertEqual(child.returncode, 0)
                self.assertEqual(child.stdout, b''); self.assertEqual(child.stderr, b'')
                self.assertEqual(lock.stat().st_ino, inode)
        with self.make_transaction().exclusive():
            self.assertEqual(lock.stat().st_ino, inode)
        self.assertEqual(lock.stat().st_mode & 0o777, 0o600)

    def test_process_exit_releases_lock_without_deleting_its_inode(self):
        child = self.child('import os\nwith tx.exclusive(): os._exit(0)\n')
        self.assertEqual(child.returncode, 0)
        inode = (self.private/t.LOCK).stat().st_ino
        with self.transaction.exclusive(): pass
        self.assertEqual((self.private/t.LOCK).stat().st_ino, inode)

    def test_exception_releases_lock_and_preserves_original_exception(self):
        with self.assertRaisesRegex(RuntimeError, '^synthetic$'):
            with self.transaction.exclusive(): raise RuntimeError('synthetic')
        with self.make_transaction().exclusive(): pass

    def test_rejects_symlink_lock_without_touching_target(self):
        target = self.private/'target'; target.write_bytes(b'unchanged'); target.chmod(0o600)
        (self.private/t.LOCK).symlink_to(target)
        with self.assertRaises(OSError):
            with self.transaction.exclusive(): self.fail('followed symlink')
        self.assertEqual(target.read_bytes(), b'unchanged')

    def test_rejects_hardlinked_lock_and_insecure_mode(self):
        lock = self.private/t.LOCK; lock.touch(mode=0o600)
        os.link(lock, self.private/'alias')
        with self.assertRaisesRegex(f.SetupError, '^transaction_lock_changed$'):
            with self.transaction.exclusive(): self.fail('accepted hardlink')
        (self.private/'alias').unlink(); lock.chmod(0o644)
        with self.assertRaisesRegex(f.SetupError, '^transaction_lock_changed$'):
            with self.transaction.exclusive(): self.fail('accepted public lock')

    def test_inspection_does_not_create_a_lock(self):
        self.assertIsNone(self.transaction.open_journal()); self.transaction.require_closed()
        self.assertEqual(list(self.private.iterdir()), [])


class InstallerExclusionTests(Base):
    def test_retarget_and_reroute_refuse_before_planning_when_another_writer_owns_lock(self):
        holder = t.Transaction(self.private, self.agents, self.services)
        with holder.exclusive(), patch.object(self.installer, 'installed', side_effect=AssertionError('plan read')):
            for method in (self.installer.retarget, self.installer.reroute):
                with self.subTest(method=method.__name__):
                    with self.assertRaisesRegex(f.SetupError, '^transaction_busy$'):
                        method({}, self.transaction, build=self.build)
        self.assertEqual(self.changed(), []); self.assertEqual(self.services.calls, [])
        self.assertFalse(self.transaction.journal_path.exists())

    def test_retarget_holds_lock_during_plan_reads_and_rollback(self):
        other = t.Transaction(self.private, self.agents, self.services)
        installed = self.installer.installed
        observed = []
        def assert_excluded():
            with self.assertRaisesRegex(f.SetupError, '^transaction_busy$'):
                with other.exclusive(): self.fail('concurrent writer entered')
        def planning(transaction):
            assert_excluded(); observed.append('planning'); return installed(transaction)
        def fault(phase):
            assert_excluded(); observed.append(phase)
            if phase == 'switched': raise KeyboardInterrupt()
        self.transaction.fault = fault
        with patch.object(self.installer, 'installed', side_effect=planning):
            with self.assertRaisesRegex(f.SetupError, '^retarget_failed_previous_restored$'):
                self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        self.assertEqual(observed[0], 'planning'); self.assertIn('rolling_back', observed)
        self.assertEqual(observed[-1], 'rolled_back'); self.assertEqual(self.changed(), [])
        with other.exclusive(): pass


if __name__ == '__main__': unittest.main()
