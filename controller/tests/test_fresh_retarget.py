"""Printer switch, sign-out and reroute with rollback (§3.5, §3.10, §4.7). Offline: fake runtime and services."""
import base64
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import sqlite3
import tempfile
import unittest
from controller import fresh_install as f
from controller import fresh_transaction as t
from controller import fresh_update as u
from controller.server.native_server import admitted_manifest
from controller.tests.test_fresh_update import Services, make_app, runtime
from controller.tests.test_fresh_split import activation_value

PRINTER = {'name': 'Synthetic H2C', 'host': '192.168.1.22', 'serial': 'SYNTHETIC12345'}
OTHER = {'name': 'Second printer', 'host': '192.168.1.40', 'serial': 'SYNTHETIC67890'}


def tls(private, hostname):
    cert = b'-----BEGIN CERTIFICATE-----\n' + base64.b64encode(b'synthetic-offline-DER') + b'\n-----END CERTIFICATE-----\n'
    f.write_once(private/'controller-key.pem', b'synthetic-private-key'); f.write_once(private/'controller.pem', cert); return cert


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve(); self.base.chmod(0o700)
        self.app = self.base/'Applications/Studio Companion.app'; self.build = make_app(self.app, 'old')
        self.root = self.base/'install'; self.private = self.root/'private'
        self.installer = f.FreshInstaller(self.root, runtime(self.app), tls=tls)
        self.installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': activation_value()})
        self.installer.prepare_printer({'printer': PRINTER})
        self.agents = self.base/'LaunchAgents'; self.agents.mkdir(mode=0o700)
        for label, value in f.service_definitions(self.root, runtime(self.app).helper, runtime(self.app).source).items():
            fd = os.open(self.agents/(label + '.plist'), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, 'wb') as stream: stream.write(plistlib.dumps(value, sort_keys=True))
        self.services = Services(self.app); self.faults = []
        self.transaction = t.Transaction(self.private, self.agents, self.services, fault=self.fault)
        self.before = self.snapshot()

    def fault(self, phase):
        if phase in self.faults: self.faults.remove(phase); raise KeyboardInterrupt()

    def snapshot(self):
        return {path.name: path.read_bytes() for path in self.private.iterdir() if path.is_file() and path.name not in ('update.json', t.LOCK)}

    def changed(self):
        after = self.snapshot()
        return sorted(name for name in set(after) | set(self.before) if after.get(name) != self.before.get(name))

    def current_history_marker(self):
        from controller.further_printers import FileStore, NAME
        from controller.remote_access import direct_tag_key
        gateway = json.loads(f.read_private(self.private/'gateway.json'))
        store = FileStore(self.private/NAME, direct_tag_key(gateway['secret']))
        self.assertTrue(store.pairing_history_complete([]))
        return 'pairing-history-' + store.scope + '.json'

    def admitted(self):
        return admitted_manifest(self.private/'installation.json', runtime_factory=runtime)


class RetargetTests(Base):
    def test_switch_checks_secondary_hold_before_commit_and_again_after_stop(self):
        folder = self.root / "state" / ("printer-" + f.digest(OTHER["serial"].encode()))
        folder.mkdir(mode=0o700)
        def ledger(name, table):
            path = folder / (name + ".sqlite3")
            db = sqlite3.connect(path, isolation_level=None)
            self.addCleanup(db.close)
            path.chmod(0o600)
            db.execute(f"CREATE TABLE {table} (state TEXT, acknowledged INTEGER)")
            return db
        jobs = ledger("lan-prints", "lan_print_jobs")
        ledger("printer-storage", "printer_storage_operations")
        jobs.execute("INSERT INTO lan_print_jobs VALUES('uncertain', 0)")
        with self.assertRaisesRegex(f.SetupError, "printer_recovery_required"):
            self.installer.retarget({"printer": OTHER, "rotate": True}, self.transaction, build=self.build)
        self.assertEqual(self.services.calls, [])
        self.assertFalse(self.changed())
        jobs.execute("UPDATE lan_print_jobs SET acknowledged=1")
        stop = self.transaction.stop_services
        def raced():
            stop()
            jobs.execute("UPDATE lan_print_jobs SET acknowledged=0")
        self.transaction.stop_services = raced
        with self.assertRaisesRegex(f.SetupError, "previous_restored"):
            self.installer.retarget({"printer": OTHER, "rotate": True}, self.transaction, build=self.build)
        self.assertEqual(self.admitted()[2]["expectedPrinterSerial"], PRINTER["serial"])

    def test_switch_rewrites_only_the_printer_records_and_services_admit_them(self):
        result = self.installer.retarget({'printer': OTHER, 'rotate': True}, self.transaction, build=self.build)
        self.assertTrue(result['retargeted']); self.assertTrue(result['rotated'])
        self.assertEqual(self.changed(), ['Studio Companion Setup.json', 'controller.json', 'gateway.json', 'installation.json',
                                          self.current_history_marker(), 'remote.json', 'setup-intent.json', 'worker.json'])
        manifest, config, worker = self.admitted()
        self.assertEqual(worker['expectedPrinterSerial'], OTHER['serial']); self.assertEqual(worker['reports']['host'], OTHER['host'])
        gateway = json.loads(f.read_private(self.private/'gateway.json'))
        self.assertEqual(gateway['targets'], ['127.0.0.1:9443', '192.168.1.40:8883', '192.168.1.40:322'])
        context = json.loads(f.read_private(self.private/'Studio Companion Setup.json'))
        self.assertEqual(context['printer'], OTHER)
        self.assertEqual(context['manifest']['sha256'], f.digest(f.read_private(self.private/'installation.json')))
        old = json.loads(self.before['controller.json']); new = json.loads(f.read_private(self.private/'controller.json'))
        self.assertEqual(old['controller_id'], new['controller_id']); self.assertNotEqual(old['bearer_token'], new['bearer_token'])
        self.assertEqual([c[0] for c in self.services.calls], ['stop', 'stop', 'gone', 'start', 'start'])
        self.assertEqual(json.loads(f.read_private(self.private/'update.json', 1 << 20))['operation'], 'retarget')

    def test_without_rotate_identity_tls_and_credentials_are_untouched(self):
        self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        for name in ('controller.json', 'controller.pem', 'controller-key.pem', 'host.json', 'host.endpoint', 'activation.json', 'identity-intent.json'):
            self.assertEqual(f.read_private(self.private/name), self.before[name], name)
        remote = json.loads(f.read_private(self.private/'remote.json')); old = json.loads(self.before['remote.json'])
        self.assertEqual(remote['secret'], old['secret']); self.assertEqual(remote['relay_secret'], old['relay_secret'])
        self.assertEqual(remote['printer_serial_sha256'], f.digest(OTHER['serial'].encode()))

    def test_host_only_change_keeps_the_serial(self):
        moved = {**PRINTER, 'host': '192.168.1.77'}
        self.installer.retarget({'printer': moved}, self.transaction, build=self.build)
        _, _, worker = self.admitted()
        self.assertEqual(worker['expectedPrinterSerial'], PRINTER['serial']); self.assertEqual(worker['reports']['host'], '192.168.1.77')
        self.assertNotIn('controller.json', self.changed())

    def test_sign_out_changes_only_the_token_and_gateway_secret(self):
        self.installer.retarget({'printer': PRINTER, 'rotate': True}, self.transaction, build=self.build)
        self.assertEqual(self.changed(), ['Studio Companion Setup.json', 'controller.json', 'gateway.json', 'installation.json', self.current_history_marker(), 'remote.json'])
        old, new = json.loads(self.before['remote.json']), json.loads(f.read_private(self.private/'remote.json'))
        self.assertEqual({k for k in old if old[k] != new[k]}, {'secret'})
        oldg, newg = json.loads(self.before['gateway.json']), json.loads(f.read_private(self.private/'gateway.json'))
        self.assertEqual({k for k in oldg if oldg[k] != newg[k]}, {'secret'}); self.assertEqual(newg['secret'], new['secret'])
        self.admitted()

    def test_same_printer_without_rotate_is_a_no_op(self):
        self.assertEqual(self.installer.retarget({'printer': PRINTER}, self.transaction, build=self.build)['changed'], 0)
        self.assertEqual(self.services.calls, []); self.assertEqual(self.changed(), [])

    def test_fault_at_each_phase_restores_the_exact_bytes(self):
        for phase in ('stopping', 'switched', 'health_check'):
            with self.subTest(phase=phase):
                self.faults = [phase]
                with self.assertRaisesRegex(f.SetupError, 'retarget_failed_previous_restored'):
                    self.installer.retarget({'printer': OTHER, 'rotate': True}, self.transaction, build=self.build)
                self.assertEqual(self.changed(), []); self.admitted()
                self.assertEqual(json.loads(f.read_private(self.private/'update.json', 1 << 20))['phase'], 'rolled_back')

    def test_health_failure_rolls_back(self):
        self.services.unhealthy = {self.build}
        with self.assertRaises(f.SetupError): self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        self.assertEqual(self.changed(), [])

    def test_crash_is_finished_by_fresh_update_recover(self):
        class Crash(BaseException): pass
        def crash(phase):
            if phase == 'switched': raise Crash()
        self.transaction.fault = crash
        # A crash in the middle (no rollback in this process): the journal stays open.
        original = self.transaction.restore
        self.transaction.restore = lambda journal, undo=None: (_ for _ in ()).throw(Crash())
        with self.assertRaises(Crash): self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        self.transaction.restore = original; self.transaction.fault = lambda phase: None
        self.assertNotEqual(self.changed(), [])
        updater = u.FreshUpdater(self.root, self.agents, self.services, runtime=runtime, copy=shutil.copytree, others=lambda app, pids: [])
        with self.assertRaisesRegex(f.SetupError, 'recovery_required'): updater.apply(self.app, 'a'*64)
        with self.assertRaisesRegex(f.SetupError, 'recovery_required'):
            self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        self.assertEqual(updater.recover(), 'rolled_back'); self.assertEqual(self.changed(), []); self.admitted()

    def test_refused_while_an_update_journal_is_open_and_with_changed_seals(self):
        f.write_once(self.private/'update.json', f.canonical({'phase': 'switched', 'records': {}}))
        with self.assertRaisesRegex(f.SetupError, 'recovery_required'):
            self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        (self.private/'update.json').unlink()
        worker = self.private/'worker.json'; raw = worker.read_bytes(); worker.write_bytes(raw + b' ')
        with self.assertRaisesRegex(f.SetupError, 'installation_file_changed'):
            self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        worker.write_bytes(raw)
        with self.assertRaises((f.SetupError, ValueError)):
            self.installer.retarget({'printer': {**OTHER, 'host': '8.8.8.8'}}, self.transaction, build=self.build)
        self.assertEqual(self.services.calls, [])

    def guard_sigterm(self):
        """If the hold ever failed, the test would see this instead of the runner being killed."""
        reached = []
        def guard(signum, frame): reached.append(signum)
        previous = signal.signal(signal.SIGTERM, guard)
        self.addCleanup(signal.signal, signal.SIGTERM, previous)
        return guard, reached

    def test_sigterm_while_switching_waits_for_the_commit(self):
        # The window ends a call past its deadline with SIGTERM (review protocol #3, relay #3).
        guard, reached = self.guard_sigterm(); requests = t.DEFERRED.requests
        def terminate(phase):
            if phase == 'switched': os.kill(os.getpid(), signal.SIGTERM)
        self.transaction.fault = terminate
        result = self.installer.retarget({'printer': OTHER, 'rotate': True}, self.transaction, build=self.build)
        self.assertTrue(result['retargeted']); self.assertEqual(reached, [])
        self.assertEqual(t.DEFERRED.requests, requests + 1)
        self.assertEqual(json.loads(f.read_private(self.private/'update.json', 1 << 20))['phase'], 'committed')
        self.assertEqual([c[0] for c in self.services.calls], ['stop', 'stop', 'gone', 'start', 'start'], 'Both services run again')
        self.assertIs(signal.getsignal(signal.SIGTERM), guard, 'The handler before the change is back')
        self.admitted()

    def test_sigterm_during_a_rollback_waits_until_rolled_back(self):
        guard, reached = self.guard_sigterm()
        def fail_then_terminate(phase):
            if phase == 'health_check': raise KeyboardInterrupt()
            if phase == 'rolling_back': os.kill(os.getpid(), signal.SIGTERM)
        self.transaction.fault = fail_then_terminate
        with self.assertRaisesRegex(f.SetupError, 'retarget_failed_previous_restored'):
            self.installer.retarget({'printer': OTHER, 'rotate': True}, self.transaction, build=self.build)
        self.assertEqual(reached, []); self.assertEqual(self.changed(), []); self.admitted()
        self.assertEqual(json.loads(f.read_private(self.private/'update.json', 1 << 20))['phase'], 'rolled_back')
        self.assertEqual([c[0] for c in self.services.calls][-3:], ['gone', 'start', 'start'], 'The restored services run')
        self.assertIs(signal.getsignal(signal.SIGTERM), guard)
        # Outside a transaction SIGTERM keeps its usual meaning.
        os.kill(os.getpid(), signal.SIGTERM); self.assertEqual(reached, [signal.SIGTERM])

    def test_succeeds_with_the_connector_running_but_not_ready(self):
        seen = []
        original = self.services.healthy
        def healthy(builds, probes): seen.append(probes); return original(builds, probes)
        self.services.healthy = healthy
        self.installer.retarget({'printer': OTHER}, self.transaction, build=self.build)
        self.assertEqual(seen[0][f.REMOTE_LABEL], {'kind': 'process_running'})
        self.assertEqual(seen[0][f.LABEL]['kind'], 'controller_https')


class RerouteTests(Base):
    def test_reroute_rewrites_the_route_records_only(self):
        new = activation_value(1)
        result = self.installer.reroute({'activation': new}, self.transaction, build=self.build)
        self.assertTrue(result['rerouted'])
        # Same relay address: host.endpoint keeps its bytes.
        self.assertEqual(self.changed(), ['Studio Companion Setup.json', 'activation.json', 'host.json',
                                          'identity-intent.json', 'installation.json', 'remote.json', 'setup-intent.json'])
        host = json.loads(f.read_private(self.private/'host.json'))
        self.assertEqual((host['username'], host['secret']), (new['host_username'], new['host_secret']))
        remote = json.loads(f.read_private(self.private/'remote.json')); old = json.loads(self.before['remote.json'])
        self.assertEqual((remote['relay_username'], remote['relay_secret']), (new['app_username'], new['app_secret']))
        self.assertEqual(remote['secret'], old['secret'])
        for name in ('controller.json', 'gateway.json', 'worker.json', 'controller.pem'):
            self.assertEqual(f.read_private(self.private/name), self.before[name])
        self.admitted()

    def test_same_route_and_reset_after_install_are_refused(self):
        with self.assertRaisesRegex(f.SetupError, 'route_unchanged'):
            self.installer.reroute({'activation': activation_value()}, self.transaction, build=self.build)
        with self.assertRaisesRegex(f.SetupError, 'already_installed'):
            self.installer.reset_activation({'activation': activation_value(1)})
        self.assertEqual(self.changed(), [])

    def test_failed_reroute_leaves_the_old_route_served(self):
        self.faults = ['health_check']
        with self.assertRaisesRegex(f.SetupError, 'reroute_failed_previous_restored'):
            self.installer.reroute({'activation': activation_value(1)}, self.transaction, build=self.build)
        self.assertEqual(self.changed(), []); self.admitted()


if __name__ == '__main__': unittest.main()
