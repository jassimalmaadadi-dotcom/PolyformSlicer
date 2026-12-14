"""Night updates (Q9 automatic): the one-time night-agent migration and the night gates. Offline fakes only."""
from datetime import datetime
import json
import os
from pathlib import Path
import plistlib
import shutil
import time
import unittest
from controller import fresh_install as f
from controller import fresh_update as u
from controller.tests.test_fresh_retarget import Base
from controller.tests.test_fresh_update import IdleActivity, make_app, runtime


class NightServices:
    """The update fakes plus the night agent's add/remove."""
    def __init__(self, inner): self.inner, self.agents = inner, []
    def __getattr__(self, name): return getattr(self.inner, name)
    def add_agent(self, label, path): self.agents.append(('add', label)); self.inner.calls.append(('add_agent', label))
    def remove_agent(self, label): self.agents.append(('remove', label)); self.inner.calls.append(('remove_agent', label))


class NightTests(IdleActivity, Base):
    def setUp(self):
        super().setUp()
        # An owner-shaped layout: only the two services, from before the night agent.
        (self.agents/(f.UPDATE_LABEL + '.plist')).unlink()
        self.candidate = self.base/'updates/ready/Studio Companion.app'; self.new_build = make_app(self.candidate, 'new')
        for app, number in ((self.app, '30'), (self.candidate, '31')):
            (app/'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleVersion': number, 'CFBundleExecutable': 'studio-printer-link',
                'CFBundleIdentifier': 'org.polyform.Studio.ControllerPrinterLink', 'StudioFreshSetupAvailable': True}))
        self.night_services = NightServices(self.services)
        self.updater = u.FreshUpdater(self.root, self.agents, self.night_services, runtime=runtime,
                                      copy=lambda source, target: shutil.copytree(source, target), others=lambda app, pids: self.windows)
        self.windows = []
        self.old_build = self.build
        self.seed_idle()

    def night(self, hour=3, **kw):
        return self.updater.night(self.candidate, now=lambda: datetime(2026, 11, 15, hour, 31), **kw)

    def test_migration_adds_the_night_agent_once_and_keeps_both_services_byte_identical(self):
        plan, seal = self.updater.inspect(self.candidate)
        self.assertIn(f.UPDATE_LABEL, plan['add_agents'])
        services = {label: (self.agents/(label + '.plist')).read_bytes() for label in (f.LABEL, f.REMOTE_LABEL)}
        self.assertEqual(self.night()['outcome'], 'installed')
        self.assertEqual(self.night_services.agents, [('add', f.UPDATE_LABEL)])
        expected = f.service_definitions(self.root, runtime(self.app).helper, runtime(self.app).source)[f.UPDATE_LABEL]
        self.assertEqual(plistlib.loads((self.agents/(f.UPDATE_LABEL + '.plist')).read_bytes()), expected)
        self.assertEqual({label: (self.agents/(label + '.plist')).read_bytes() for label in services}, services)
        # A later update finds it present and adds nothing.
        newer = self.base/'updates/next/Studio Companion.app'; make_app(newer, 'newer')
        self.assertEqual(self.updater.inspect(newer)[0]['add_agents'], {})

    def test_rollback_removes_the_added_agent(self):
        self.services.unhealthy = {self.new_build}
        result = self.night()
        self.assertEqual(result['outcome'], 'rolled_back'); self.assertEqual(result['failures'], 1)
        self.assertFalse((self.agents/(f.UPDATE_LABEL + '.plist')).exists())
        self.assertIn(('remove', f.UPDATE_LABEL), self.night_services.agents)
        self.assertEqual((self.app/'Contents/MacOS/studio-printer-link').read_bytes(), b'helper old')
        status = json.loads(f.read_private(self.private/u.STATUS))
        self.assertEqual((status['outcome'], status['failures']), ('rolled_back', 1))
        self.assertEqual(self.night()['failures'], 2)

    def test_gates_leave_everything_as_it_is(self):
        self.assertEqual(self.night(hour=9)['outcome'], 'outside_night')
        self.assertEqual(self.night(hour=2)['outcome'], 'outside_night')
        self.assertEqual(self.night(busy=lambda app: True)['outcome'], 'busy')
        self.windows = [4242]
        self.assertEqual(self.night()['outcome'], 'window_open')
        self.windows = []
        self.assertEqual(self.services.calls, [])
        self.assertEqual((self.app/'Contents/MacOS/studio-printer-link').read_bytes(), b'helper old')
        self.assertFalse((self.agents/(f.UPDATE_LABEL + '.plist')).exists())

    def test_same_build_is_up_to_date_and_missing_candidate_is_no_update(self):
        self.assertEqual(self.night()['outcome'], 'installed')
        self.assertEqual(self.night()['outcome'], 'up_to_date')
        shutil.rmtree(self.candidate)
        self.assertEqual(self.night()['outcome'], 'no_update')
        self.assertEqual(json.loads(f.read_private(self.private/u.STATUS))['failures'], 0)

    def test_open_journal_is_recovered_first(self):
        def crash(phase):
            if phase == 'switched': raise KeyboardInterrupt()
        self.updater.fault = crash
        self.night_services.inner.fail_start = 1
        with self.assertRaises(OSError): self.updater.apply(self.candidate, self.updater.inspect(self.candidate)[1])
        self.updater.fault = lambda phase: None
        self.assertIsNotNone(self.updater.transaction.open_journal())
        self.assertEqual(self.night()['outcome'], 'recovered')
        self.assertIsNone(self.updater.transaction.open_journal())
        self.assertEqual((self.app/'Contents/MacOS/studio-printer-link').read_bytes(), b'helper old')
        self.assertFalse((self.agents/(f.UPDATE_LABEL + '.plist')).exists())

    def test_running_agent_never_removes_itself_during_migration_recovery(self):
        journal = self.interrupt_update()
        self.assertEqual(self.night(own_processes=(1234, 1235))['reason'], 'recovery_required')
        self.assert_recovery_deferred(journal)
        self.assertEqual(self.updater.recover(), 'rolled_back')

    def interrupt_update(self):
        def crash(phase):
            if phase == 'switched': raise KeyboardInterrupt()
        self.updater.fault = crash
        self.night_services.inner.fail_start = 1
        with self.assertRaises(OSError): self.updater.apply(self.candidate, self.updater.inspect(self.candidate)[1])
        self.updater.fault = lambda phase: None
        self.assertIsNotNone(self.updater.transaction.open_journal())
        self.services.calls.clear(); self.night_services.agents.clear()
        return self.updater.journal.read_bytes()

    def assert_recovery_deferred(self, journal):
        self.assertEqual(self.updater.journal.read_bytes(), journal)
        self.assertEqual(self.services.calls, [])
        self.assertEqual(self.night_services.agents, [])
        self.assertIsNotNone(self.updater.transaction.open_journal())

    def test_open_window_defers_recovery_without_stopping_services_or_changing_journal(self):
        journal = self.interrupt_update()
        self.windows = [4242]
        self.assertEqual(self.night()['outcome'], 'window_open')
        self.assert_recovery_deferred(journal)
        self.windows = []
        self.assertEqual(self.night()['outcome'], 'recovered')
        self.assertIsNone(self.updater.transaction.open_journal())

    def test_busy_connection_defers_recovery_even_without_a_candidate(self):
        journal = self.interrupt_update()
        shutil.rmtree(self.candidate)
        self.assertEqual(self.night(busy=lambda app: True)['outcome'], 'busy')
        self.assert_recovery_deferred(journal)
        self.assertEqual(self.night()['outcome'], 'recovered')

    def test_another_transaction_blocks_night_apply_and_recover_without_status_write(self):
        from controller.fresh_transaction import Transaction
        plan, seal = self.updater.inspect(self.candidate)
        self.updater._status('refused', failed=True)
        before = self.snapshot()
        holder = Transaction(self.private, self.agents, self.services)
        with holder.exclusive():
            self.assertEqual(self.night()['outcome'], 'busy')
            with self.assertRaisesRegex(f.SetupError, '^transaction_busy$'):
                self.updater.apply(self.candidate, seal)
            with self.assertRaisesRegex(f.SetupError, '^transaction_busy$'):
                self.updater.recover()
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.services.calls, [])
        self.assertFalse(self.updater.journal.exists())
        self.assertEqual(self.night()['outcome'], 'installed')

    def test_update_probe_requires_ready_only_if_ready_before(self):
        seen = []
        original = self.services.healthy
        def healthy(builds, probes): seen.append(probes); return original(builds, probes)
        self.services.healthy = healthy
        self.night()
        self.assertEqual(seen[0][f.REMOTE_LABEL],
                         {'kind': 'connector_build', 'path': str(self.private/'connector-health.json')})
        journal = json.loads(f.read_private(self.private/'update.json', 1 << 26))
        self.assertIs(journal['connector_ready_before'], False); self.assertEqual(journal['phase'], 'committed')
        self.assertEqual(journal['operation'], 'update')

    def test_night_rechecks_children_after_staging_and_never_stops_an_active_service(self):
        name = 'printer-' + 'f' * 64
        (self.state/name).mkdir(mode=0o700)
        jobs = self.database(name + '/lan-prints', 'CREATE TABLE lan_print_jobs(state TEXT, acknowledged INTEGER)')
        transfers = self.database(name + '/printer-storage', 'CREATE TABLE printer_storage_operations(state TEXT, acknowledged INTEGER)')
        for db, table, state in [(jobs, 'lan_print_jobs', 'uploading'), (transfers, 'printer_storage_operations', 'running')]:
            db.execute(f'INSERT INTO {table} VALUES (?,0)', (state,))
            self.assertEqual(self.night()['outcome'], 'busy')
            self.assertFalse(self.services.calls)
            db.execute(f"UPDATE {table} SET state='failed', acknowledged=1")
        late = {**self.status, 'secondary_printer_activity': [{'printer_serial_sha256': 'f' * 64, 'state': 'preparing'}]}
        self.updater.activity.side_effect = [self.status, late]
        self.assertEqual(self.night()['outcome'], 'busy')
        self.assertFalse(self.services.calls)
        self.assertFalse((self.app.parent/u.WORK).exists())
        self.updater.activity.side_effect = None
        self.assertEqual(self.night()['outcome'], 'installed')

    def test_ready_connector_before_means_ready_required_after(self):
        self.relay(ready=True)
        seen = []
        original = self.services.healthy
        def healthy(builds, probes): seen.append(probes); return original(builds, probes)
        self.services.healthy = healthy
        self.night()
        self.assertEqual(seen[0][f.REMOTE_LABEL]['kind'], 'connector_file')

    def test_relay_stream_active_reads_only_a_fresh_count(self):
        self.assertFalse(u.relay_stream_active(self.private))
        self.relay(ready=True, streams=2)
        self.assertTrue(u.relay_stream_active(self.private))


if __name__ == '__main__': unittest.main()
