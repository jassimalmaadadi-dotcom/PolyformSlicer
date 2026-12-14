"""In-place update of the single Companion app. Offline: fake runtime, services and copies."""
import base64
from contextlib import redirect_stdout
from datetime import datetime, timezone
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import sqlite3
import sys
import tempfile
import time
import types
import unittest
from unittest.mock import patch, Mock
import uuid
from controller import fresh_install as f
from controller import fresh_update as u
from controller.server.native_server import admitted_manifest

TEAM = 'ABCDE12345'


def make_app(app, tag):
    """A stand-in signed app: a helper, a runtime manifest and a release identity that differ by tag."""
    for part in ('Contents/MacOS', 'Contents/Resources/FreshRuntime/source/controller'):
        (app/part).mkdir(parents=True, mode=0o700)
    for folder in [app, *[p for p in app.rglob('*') if p.is_dir()]]: folder.chmod(0o700)
    f.write_once(app/'Contents/MacOS/studio-printer-link', ('helper ' + tag).encode())
    build = {'build_id': f.digest(tag.encode()), 'version': '1.0 (' + tag + ')', 'client_min': 1, 'client_max': 2,
             'remote_protocol': 3, 'data_read_min': 1, 'data_read_max': 1, 'data_write': 1}
    f.write_once(app/'Contents/Resources/FreshRuntime/source/controller/companion-build.json', f.canonical(build))
    f.write_once(app/'Contents/Resources/FreshRuntime/manifest.json', f.canonical({'team': TEAM, 'tag': tag}))
    return build['build_id']


def runtime(app):
    app = Path(app); helper = app/'Contents/MacOS/studio-printer-link'
    raw = (app/'Contents/Resources/FreshRuntime/manifest.json').read_bytes()
    return types.SimpleNamespace(app=app, helper=helper, helper_hash=f.qualified_file(helper), python=app/'python',
                                 source=app/'Contents/Resources/FreshRuntime/source', manifest_hash=f.digest(raw))


class Services:
    def __init__(self, app): self.app, self.calls, self.unhealthy, self.fail_start = app, [], set(), 0
    def pid(self, label): return 100 + u.LABELS.index(label)
    def stop(self, label): self.calls.append(('stop', label))
    def wait_gone(self): self.calls.append(('gone',))
    def start(self, label, path):
        if self.fail_start: self.fail_start -= 1; raise OSError('synthetic start failure')
        self.calls.append(('start', label, str(path)))
    def remove_agent(self, label): self.calls.append(('unload', label))
    def healthy(self, builds, probes):
        app = self.app if self.app.exists() else self.app.with_name(u.BRANDED_APP_NAME)
        installed = json.loads((app/'Contents/Resources/FreshRuntime/source/controller/companion-build.json').read_bytes())['build_id']
        return set(builds.values()) == {installed} and installed not in self.unhealthy


class IdleActivity:
    """Offline cached status and real SQLite ledgers for all update entry points."""
    def seed_idle(self):
        self.state = self.root/'state'
        self.jobs = self.database('jobs', 'CREATE TABLE jobs(state TEXT)')
        self.lan = self.database('lan-prints', 'CREATE TABLE lan_print_jobs(state TEXT, acknowledged INTEGER)')
        self.relay()
        self.status = {'ok': True, 'controller_id': json.loads(f.read_private(self.private/'controller.json'))['controller_id'],
                       'companion_build': {'build_id': self.old_build}, 'printer': None,
                       'unresolved_print_ids': [], 'lan_print': {'blocking_state': None}}
        self.updater.activity = Mock(return_value=self.status)

    def database(self, name, query):
        path = self.state/(name+'.sqlite3')
        db = sqlite3.connect(path, isolation_level=None)
        self.addCleanup(db.close)
        path.chmod(0o600)
        db.execute(query)
        return db

    def relay(self, **extra):
        path = self.private/'connector-health.json'
        path.write_bytes(f.canonical({'build_id': self.old_build, 'ready': False, 'pid': 101,
                                      'updated': time.time(), **extra}))
        path.chmod(0o600)


class UpdateFixture(IdleActivity):
    old_name = new_name = 'Studio Companion.app'

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve(); self.base.chmod(0o700)
        self.app = self.base/'Applications'/self.old_name; self.old_build = make_app(self.app, 'old')
        self.candidate = self.base/'staging'/self.new_name; self.new_build = make_app(self.candidate, 'new')
        activation = f.private_dir(self.base/'activation')/'activation.json'
        f.write_once(activation, f.canonical({'schema_version': 2, 'remote_protocol': 3, 'kind': 'studio_remote_activation',
            'activation_id': str(uuid.uuid4()), 'proxy_host': 'relay.example.com', 'app_username': 'studio-app-' + ('a'*24),
            'app_secret': 'b'*64, 'host_username': 'studio-host-' + ('c'*24), 'host_secret': 'd'*64}))
        def tls(private, hostname):
            cert = b'-----BEGIN CERTIFICATE-----\n' + base64.b64encode(b'synthetic-offline-DER') + b'\n-----END CERTIFICATE-----\n'
            f.write_once(private/'controller-key.pem', b'synthetic-private-key'); f.write_once(private/'controller.pem', cert); return cert
        self.root = self.base/'install'; self.private = self.root/'private'
        f.FreshInstaller(self.root, runtime(self.app), tls=tls).prepare({'printer': {'name': 'Synthetic H2C', 'host': '192.168.1.22',
            'serial': 'SYNTHETIC12345'}, 'hostname': 'synthetic-mac.local', 'activation_path': str(activation)})
        self.agents = self.base/'LaunchAgents'; self.agents.mkdir(mode=0o700)
        for label, value in f.service_definitions(self.root, runtime(self.app).helper, runtime(self.app).source).items():
            fd = os.open(self.agents/(label + '.plist'), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, 'wb') as stream: stream.write(plistlib.dumps(value, sort_keys=True))
        self.services = Services(self.app); self.open_windows = []
        self.updater = u.FreshUpdater(self.root, self.agents, self.services, runtime=runtime,
                                      copy=lambda source, target: shutil.copytree(source, target), others=lambda app, pids: self.open_windows)
        self.seed_idle()
        self.records = {name: f.read_private(self.private/name) for name in u.RECORDS}
        self.kept = {name: f.read_private(self.private/name) for name in ('controller.json', 'remote.json', 'gateway.json', 'host.json',
                                                                           'controller.pem', 'controller-key.pem')}

    def helper_text(self): return (self.app/'Contents/MacOS/studio-printer-link').read_bytes()
    def assert_untouched(self):
        self.assertEqual(self.helper_text(), b'helper old')
        self.assertEqual({name: f.read_private(self.private/name) for name in u.RECORDS}, self.records)
        admitted_manifest(self.private/'installation.json', runtime_factory=runtime)
        self.assertFalse((self.app.parent/u.WORK).exists())


class FreshUpdateTests(UpdateFixture, unittest.TestCase):
    def test_inspect_only_reads_and_apply_switches_in_place(self):
        plan, seal = self.updater.inspect(self.candidate)
        self.assertEqual(self.updater.inspect(self.candidate)[1], seal)
        self.assertEqual((plan['previous_build'], plan['candidate_build']), (self.old_build, self.new_build))
        self.assertEqual(self.services.calls, []); self.assert_untouched(); self.assertFalse(self.updater.journal.exists())
        previous_out = self.base/'kept/Studio Companion.app'; previous_out.parent.mkdir()
        result = self.updater.apply(self.candidate, seal, previous_out)
        self.assertEqual(result['status'], 'committed'); self.assertEqual(result['previous_app'], str(previous_out))
        self.assertEqual(self.helper_text(), b'helper new')
        self.assertEqual((previous_out/'Contents/MacOS/studio-printer-link').read_bytes(), b'helper old')
        # The new records are exactly what the service admits at start, at the same paths.
        manifest, config, worker = admitted_manifest(self.private/'installation.json', runtime_factory=runtime)
        self.assertEqual(manifest['app'], str(self.app)); self.assertEqual(worker['lan_print']['executable_sha256'], runtime(self.app).helper_hash)
        # Identity, certificate, pairing and gateway credentials are the same bytes.
        self.assertEqual({name: f.read_private(self.private/name) for name in self.kept}, self.kept)
        order = [call[0] for call in self.services.calls]
        self.assertEqual(order, ['stop', 'stop', 'gone', 'start', 'start'])
        self.assertEqual(json.loads(f.read_private(self.updater.journal, 1 << 20))['phase'], 'committed')
        self.assertFalse((self.app.parent/u.WORK).exists())
        self.assertEqual(self.candidate.joinpath('Contents/MacOS/studio-printer-link').read_bytes(), b'helper new')

    def test_going_back_restores_the_first_records_exactly(self):
        previous_out = self.base/'kept/Studio Companion.app'; previous_out.parent.mkdir()
        self.updater.apply(self.candidate, self.updater.inspect(self.candidate)[1], previous_out)
        self.status['companion_build']['build_id'] = self.new_build
        self.relay(build_id=self.new_build)
        self.updater.apply(previous_out, self.updater.inspect(previous_out)[1])
        self.assertEqual(self.helper_text(), b'helper old')
        self.assertEqual({name: f.read_private(self.private/name) for name in u.RECORDS}, self.records)
        admitted_manifest(self.private/'installation.json', runtime_factory=runtime)

    def test_unhealthy_candidate_is_replaced_by_the_previous_app_and_records(self):
        self.services.unhealthy = {self.new_build}
        with self.assertRaisesRegex(f.SetupError, 'update_failed_previous_restored'):
            self.updater.apply(self.candidate, self.updater.inspect(self.candidate)[1])
        self.assert_untouched()
        self.assertEqual(json.loads(f.read_private(self.updater.journal, 1 << 20))['phase'], 'rolled_back')
        self.assertEqual([call[0] for call in self.services.calls][-2:], ['start', 'start'])
        # The same candidate can be tried again afterwards.
        self.services.unhealthy = set()
        self.assertEqual(self.updater.apply(self.candidate, self.updater.inspect(self.candidate)[1])['status'], 'committed')

    def test_interrupted_update_is_finished_by_recover(self):
        for phase in ('stopping', 'moved', 'switched', 'health_check'):
            with self.subTest(phase=phase):
                def fault(now, phase=phase):
                    if now == phase: self.services.fail_start = 1; raise KeyboardInterrupt()
                self.updater.fault = fault
                with self.assertRaises(OSError): self.updater.apply(self.candidate, self.updater.inspect(self.candidate)[1])
                self.updater.fault = lambda now: None
                # A second update is refused until the first is put right.
                with self.assertRaisesRegex(f.SetupError, 'recovery_required|runtime|changed'):
                    self.updater.apply(self.candidate, 'a'*64)
                self.assertEqual(self.updater.recover(), 'rolled_back'); self.assert_untouched()
                self.assertEqual(self.updater.recover(), 'rolled_back')

    def test_refusals_change_nothing(self):
        seal = self.updater.inspect(self.candidate)[1]
        self.open_windows = [4242]
        with self.assertRaisesRegex(f.SetupError, 'companion_window_open'): self.updater.apply(self.candidate, seal)
        self.open_windows = []
        with self.assertRaisesRegex(f.SetupError, 'plan_changed'): self.updater.apply(self.candidate, 'a'*64)
        with self.assertRaisesRegex(f.SetupError, 'separate_candidate_required'): self.updater.inspect(self.app)
        with self.assertRaisesRegex(f.SetupError, 'previous_destination_invalid'): self.updater.apply(self.candidate, seal, self.base/'missing/x.app')
        same = self.base/'same/Studio Companion.app'; shutil.copytree(self.app, same)
        with self.assertRaisesRegex(f.SetupError, 'already_installed'): self.updater.inspect(same)
        other_team = self.base/'other/Studio Companion.app'; make_app(other_team, 'other')
        (other_team/'Contents/Resources/FreshRuntime/manifest.json').write_bytes(f.canonical({'team': 'ZZZZZ99999', 'tag': 'other'}))
        with self.assertRaisesRegex(f.SetupError, 'release_owner_mismatch'): self.updater.inspect(other_team)
        self.assertEqual(self.services.calls, []); self.assert_untouched(); self.assertFalse(self.updater.journal.exists())

    def test_changed_service_definition_or_record_is_refused(self):
        plist = self.agents/(f.LABEL + '.plist'); original = plist.read_bytes()
        value = plistlib.loads(original); value['ProgramArguments'] = ['/usr/bin/true']; plist.write_bytes(plistlib.dumps(value, sort_keys=True))
        with self.assertRaisesRegex(f.SetupError, 'service_definition_changed'): self.updater.inspect(self.candidate)
        plist.write_bytes(original)
        worker = self.private/'worker.json'; raw = f.read_private(worker); worker.write_bytes(raw.replace(b'192.168.1.22', b'192.168.1.23'))
        with self.assertRaisesRegex(f.SetupError, 'installation_file_changed'): self.updater.inspect(self.candidate)
        worker.write_bytes(raw); self.updater.inspect(self.candidate)

    def test_older_data_format_or_development_build_is_refused(self):
        identity = self.candidate/'Contents/Resources/FreshRuntime/source/controller/companion-build.json'
        value = json.loads(identity.read_bytes())
        identity.write_bytes(f.canonical({**value, 'data_read_min': 2, 'data_read_max': 2, 'data_write': 2}))
        with self.assertRaisesRegex(f.SetupError, 'incompatible_release'): self.updater.inspect(self.candidate)
        identity.write_bytes(f.canonical({**value, 'version': 'development'}))
        with self.assertRaisesRegex(f.SetupError, 'release_identity_required'): self.updater.inspect(self.candidate)


class DefaultNameMigrationTests(UpdateFixture, unittest.TestCase):
    old_name = u.LEGACY_APP_NAME
    new_name = u.BRANDED_APP_NAME

    def test_branded_migration_rebinds_existing_setup_and_all_launch_agents(self):
        plan, seal = self.updater.inspect(self.candidate)
        dest = self.app.with_name(self.new_name)
        self.assertEqual(plan['destination_app'], str(dest))
        self.updater.apply(self.candidate, seal)
        self.assertFalse(self.app.exists())
        manifest, _, worker = admitted_manifest(self.private/'installation.json', runtime_factory=runtime)
        self.assertEqual(manifest['app'], str(dest))
        self.assertEqual(worker['lan_print']['root'], str(dest))
        self.assertEqual(json.loads((self.private/'identity-intent.json').read_bytes())['app'], str(dest))
        for label, definition in f.service_definitions(self.root, runtime(dest).helper, runtime(dest).source).items():
            self.assertEqual(plistlib.loads((self.agents/(label+'.plist')).read_bytes()), definition)
        self.assertEqual({name: f.read_private(self.private/name) for name in self.kept}, self.kept)

    def test_failed_renamed_update_restores_previous_paths_and_registrations(self):
        dest = self.app.with_name(self.new_name)
        before = {p:p.read_bytes() for p in self.agents.iterdir()}
        self.services.unhealthy.add(self.new_build)
        _, seal = self.updater.inspect(self.candidate)
        with self.assertRaisesRegex(f.SetupError, 'previous_restored'):
            self.updater.apply(self.candidate, seal)
        self.assertFalse(dest.exists())
        self.assert_untouched()
        self.assertEqual({p:p.read_bytes() for p in self.agents.iterdir()}, before)
        self.assertIn(('start',u.UPDATE_LABEL,str(self.agents/(u.UPDATE_LABEL+'.plist'))), self.services.calls)

    def test_existing_unrelated_or_dangling_destination_is_preserved(self):
        dest = self.app.with_name(self.new_name)
        dest.symlink_to(self.base/'missing')
        with self.assertRaisesRegex(f.SetupError,'branded_app_already_exists'):
            self.updater.inspect(self.candidate)
        self.assertTrue(dest.is_symlink())
        self.assert_untouched()

    def test_already_copied_signed_candidate_can_be_adopted(self):
        dest = self.app.with_name(self.new_name)
        shutil.copytree(self.candidate, dest)
        _, seal = self.updater.inspect(dest)
        self.updater.apply(dest, seal)
        self.assertTrue(dest.is_dir())
        self.assertFalse(self.app.exists())
        self.assertEqual(json.loads((self.private/'installation.json').read_bytes())['app'], str(dest))


class CustomerInstallTests(UpdateFixture, unittest.TestCase):
    old_name = new_name = u.BRANDED_APP_NAME

    def setUp(self):
        super().setUp()
        self.metadata(self.app, '28')
        self.metadata(self.candidate, '29')
    def metadata(self, app, version, **extra):
        (app/'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleVersion': version, 'CFBundleExecutable': 'studio-printer-link',
            'CFBundleIdentifier': 'org.polyform.Studio.ControllerPrinterLink', 'StudioFreshSetupAvailable': True, **extra}))

    def review(self):
        return self.updater.inspect_install(self.candidate)['plan_sha256']

    def command(self, *args):
        import pwd
        output = io.StringIO()
        with patch.object(pwd, 'getpwuid', return_value=types.SimpleNamespace(pw_dir=str(self.base))), \
                patch.object(u, 'FreshUpdater', return_value=self.updater), patch.object(u, 'FreshServices', return_value=self.services), \
                patch.object(sys, 'argv', ['controller.fresh_update', *map(str,args)]), redirect_stdout(output):
            code = u.main()
        return code, json.loads(output.getvalue())

    def test_cli_review_is_read_only_and_reply_is_redacted(self):
        def snapshot():
            return {p.relative_to(self.base): p.read_bytes() if p.is_file() else None for p in self.base.rglob('*')}
        original = snapshot()
        with patch.object(u.http.client, 'HTTPSConnection', side_effect=AssertionError('network during review')):
            status, reply = self.command('inspect-install', '--candidate', self.candidate)
            self.assertEqual(status, 0)
            self.assertEqual(reply, {'status':'reviewed','plan_sha256':self.review(),'installed_build':'28',
                                     'new_build':'29','printer_actions':0})
        self.assertEqual(snapshot(), original)
        self.updater.activity.assert_not_called()
        self.assertEqual(self.services.calls, [])
        code, error = self.command('apply-install', '--candidate', self.candidate)
        self.assertEqual((code, error), (1, {'status':'failed','error':'reviewed_plan_required','printer_actions':0}))
        code, result = self.command('apply-install', '--candidate', self.candidate, '--expected-plan',reply['plan_sha256'])
        self.assertEqual((code, result), (0, {**reply,'status':'committed'}))
        self.assertEqual(self.helper_text(),b'helper new')
        self.assertEqual({name:f.read_private(self.private/name) for name in self.kept},self.kept)

    def test_metadata_is_numeric_increasing_and_bound_to_review(self):
        seal = self.review()
        for number,reason in [('28','newer_build_required'),('9','newer_build_required'),('029','install_metadata_invalid'),
                              ('29.0','install_metadata_invalid'),(29,'install_metadata_invalid'),('30','plan_changed')]:
            with self.subTest(number=number):
                self.metadata(self.candidate, number)
                with self.assertRaisesRegex(f.SetupError,reason): self.updater.apply_install(self.candidate,seal)
        self.metadata(self.candidate, '29', CFBundleIdentifier='org.example.foreign')
        with self.assertRaisesRegex(f.SetupError,'install_metadata_invalid'): self.review()
        self.metadata(self.candidate, '29')
        self.metadata(self.app, '27')
        with self.assertRaisesRegex(f.SetupError,'plan_changed'): self.updater.apply_install(self.candidate,seal)
        self.assertEqual(self.services.calls,[])
        self.assert_untouched()

    def test_installed_candidate_signature_and_same_team_rechecked(self):
        seal = self.review()
        def reject(path):
            if Path(path) == self.candidate: raise f.SetupError('runtime_identity_changed')
            return runtime(path)
        self.updater.runtime = reject
        with self.assertRaisesRegex(f.SetupError,'runtime_identity_changed'): self.updater.apply_install(self.candidate,seal)
        self.updater.runtime = runtime
        manifest = self.candidate/'Contents/Resources/FreshRuntime/manifest.json'
        manifest.write_bytes(f.canonical({'team':'ZZZZZ99999','tag':'new'}))
        with self.assertRaisesRegex(f.SetupError,'release_owner_mismatch'): self.review()
        with self.assertRaisesRegex(f.SetupError,'separate_candidate_required'): self.updater.inspect_install(self.app)
        self.assertEqual(self.services.calls,[])

    def test_ledger_unavailable_and_relay_friction_fail_closed(self):
        seal = self.review()
        for change in ({'updated':time.time()-100},{'streams':-1},{'build_id':self.new_build}):
            self.relay(**change)
            with self.assertRaisesRegex(f.SetupError,'update_activity_unavailable'): self.review()
        self.relay(streams=1)
        with self.assertRaisesRegex(f.SetupError,'update_busy'): self.updater.apply_install(self.candidate,seal)
        self.relay()
        (self.state/'jobs.sqlite3').rename(self.state/'detached.sqlite3')
        with self.assertRaisesRegex(f.SetupError,'update_activity_unavailable'): self.review()
        self.assertEqual(self.services.calls,[])
        self.assert_untouched()

    def test_recheck_rejects_windows_or_operations_that_arrive_while_staging(self):
        seal = self.review()
        original = self.updater.copy
        races = [('relay',lambda:self.relay(streams=1)),('submission',lambda:self.jobs.execute("INSERT INTO jobs VALUES ('accepted')")),
                 ('print',lambda:self.lan.execute("INSERT INTO lan_print_jobs VALUES ('sent',0)")),
                 ('window',lambda:self.open_windows.append(443))]
        for kind, inject in races:
            with self.subTest(kind=kind):
                def copy(source, target):
                    original(source, target); inject()
                self.updater.copy = copy
                with self.assertRaisesRegex(f.SetupError,'companion_window_open' if kind=='window' else 'update_busy'):
                    self.updater.apply_install(self.candidate,seal)
                self.assert_untouched()
                self.assertEqual(self.services.calls,[])
                self.relay(); self.open_windows.clear()
                self.lan.execute('DELETE FROM lan_print_jobs'); self.jobs.execute('DELETE FROM jobs')

    def test_secondary_printer_ledgers_block_an_update_even_after_removal(self):
        name = "printer-" + "f" * 64
        (self.state / name).mkdir(mode=0o700)
        printing = self.database(name + "/lan-prints", "CREATE TABLE lan_print_jobs(state TEXT, acknowledged INTEGER)")
        files = self.database(name + "/printer-storage", "CREATE TABLE printer_storage_operations(state TEXT, acknowledged INTEGER)")
        seal = self.review()
        for db, table, state in ((printing, "lan_print_jobs", "uploading"),
                                 (printing, "lan_print_jobs", "unconfirmed"),
                                 (files, "printer_storage_operations", "running"),
                                 (files, "printer_storage_operations", "uncertain")):
            db.execute(f"INSERT INTO {table} VALUES (?,0)", (state,))
            with self.assertRaisesRegex(f.SetupError, "update_busy"):
                self.updater.apply_install(self.candidate, seal)
            self.assertEqual(self.services.calls, [])
            self.assert_untouched()
            db.execute(f"UPDATE {table} SET state='failed', acknowledged=1")
        self.assertEqual(self.review(), seal)

    def test_secondary_print_needs_a_terminal_report_for_that_job_even_after_mobile_removal(self):
        digest = 'e' * 64
        name = 'printer-' + digest
        (self.state/name).mkdir(mode=0o700)
        printing = self.database(name + '/lan-prints', 'CREATE TABLE lan_print_jobs('
                                 'job_id TEXT PRIMARY KEY, updated_at REAL, state TEXT, acknowledged INTEGER)')
        self.database(name + '/printer-storage', 'CREATE TABLE printer_storage_operations(state TEXT, acknowledged INTEGER)')
        job, started = str(uuid.uuid4()), time.time() - 60
        printing.execute("INSERT INTO lan_print_jobs VALUES (?, ?, 'printing', 0)", (job, started))
        seal = self.review()
        idle = dict(printer_serial_sha256=digest, state='idle')
        self.status['printer_fleet'] = {'printers': []}
        pending = 'update_printer_confirmation_required'
        for report, reason in [([], pending), ([dict(idle, state='unknown')], pending), ([idle], pending),
                               ([dict(idle, printer_serial_sha256='d' * 64)], pending),
                               ([idle, idle], 'update_activity_unavailable'), ([dict(idle, state='printing')], 'update_busy'),
                               ([dict(idle, state='paused')], 'update_busy')]:
            with self.subTest(report=report):
                self.status['secondary_printer_activity'] = report
                with self.assertRaisesRegex(f.SetupError, reason): self.updater.apply_install(self.candidate, seal)
                self.assertEqual(self.services.calls, [])
                self.assert_untouched()
        # Even a matching idle snapshot cannot clear a newly confirmed job
        # between the status read and acquiring the submission locks.
        self.status['secondary_printer_activity'] = []
        printing.execute("CREATE TABLE secondary_print_terminal(job_id TEXT PRIMARY KEY, observed_at REAL)")
        for identifier, stamp in [(str(uuid.uuid4()), started+1), (job, started-1), (job, started),
                                  (job, time.time()+3600), (job, 'unknown')]:
            printing.execute("INSERT OR REPLACE INTO secondary_print_terminal VALUES (?,?)", (identifier, stamp))
            with self.assertRaisesRegex(f.SetupError, pending): self.updater.apply_install(self.candidate, seal)
            self.assertEqual(self.services.calls, [])
            self.assert_untouched()
        printing.execute("INSERT OR REPLACE INTO secondary_print_terminal VALUES (?,?)", (job, started+1))
        self.status['secondary_printer_activity'] = [dict(idle, state='printing')]
        with self.assertRaisesRegex(f.SetupError, 'update_busy'): self.updater.apply_install(self.candidate, seal)
        self.status['secondary_printer_activity'] = []
        self.assertEqual(self.updater.apply_install(self.candidate, seal)['status'], 'committed')

    def test_relay_and_lan_history_do_not_disable_later_updates(self):
        for state in ('uploading','sending','sent','unconfirmed','attention','uncertain'):
            self.lan.execute('INSERT INTO lan_print_jobs VALUES (?,0)',(state,))
            with self.assertRaisesRegex(f.SetupError,'update_busy'): self.review()
            self.lan.execute('DELETE FROM lan_print_jobs')
        self.lan.executemany('INSERT INTO lan_print_jobs VALUES (?,?)',
                             [('printing',0),('completed',0),('unconfirmed',1)])
        uploads = self.database('artifact-transfers', 'CREATE TABLE artifact_transfers(state TEXT)')
        uploads.execute("INSERT INTO artifact_transfers VALUES ('uploading')")
        with self.assertRaisesRegex(f.SetupError,'update_busy'): self.review()
        uploads.execute("UPDATE artifact_transfers SET state='complete'")
        incoming=self.state/'.incoming-test'
        incoming.write_bytes(b'test')
        with self.assertRaisesRegex(f.SetupError,'update_busy'): self.review()
        incoming.unlink()
        self.assertEqual(self.updater.apply_install(self.candidate,self.review())['status'],'committed')

    def test_cached_status_is_queried_only_on_apply_and_rechecked_before_stop(self):
        seal = self.review()
        stamp=datetime.now(timezone.utc).isoformat()
        for state,at,reason in [('printing',stamp,'update_busy'), ('preparing',stamp,'update_busy'),
                                ('paused',stamp,'update_busy'), ('unknown',stamp,'update_activity_unavailable'),
                                ('idle','2000-01-01T00:00:00Z','update_activity_unavailable')]:
            with self.subTest(state=state):
                self.updater.activity.side_effect=[self.status,{**self.status,'printer':{'state':state,'observed_at':at}}]
                with self.assertRaisesRegex(f.SetupError,reason): self.updater.apply_install(self.candidate,seal)
                self.assertEqual(self.services.calls,[])
                self.assert_untouched()
        self.updater.activity.side_effect=TimeoutError()
        with self.assertRaisesRegex(f.SetupError,'update_activity_unavailable'): self.updater.apply_install(self.candidate,seal)

    def test_local_status_pins_before_authorization_and_only_gets_loopback_status(self):
        plan,_ = self.updater.inspect(self.candidate,install=True)
        context, connection = Mock(), Mock()
        peer=connection.sock.getpeercert
        response=connection.getresponse.return_value
        response.status=200;response.read.return_value=f.canonical(self.status)
        with patch.object(u.ssl,'SSLContext',return_value=context),patch.object(u.http.client,'HTTPSConnection',return_value=connection) as make:
            peer.return_value=b'different'
            with self.assertRaisesRegex(f.SetupError,'update_activity_unavailable'):u.local_activity(plan)
            connection.request.assert_not_called()
            peer.return_value=b'synthetic-offline-DER'
            self.assertEqual(u.local_activity(plan),self.status)
            make.assert_called_with('127.0.0.1',9443,context=context,timeout=5)
            self.assertEqual(connection.request.call_count,1)
            self.assertEqual(connection.request.call_args.args,('GET','/v1/status'))

    def test_two_successive_upgrades_keep_distinct_private_backups(self):
        for number, tag in [('29','new'),('30','next')]:
            if number=='30':
                self.candidate=self.base/'next'/self.new_name
                make_app(self.candidate,tag)
                self.metadata(self.candidate,number)
                self.relay(build_id=self.new_build)
                self.status['companion_build']['build_id']=self.new_build
            self.assertEqual(self.updater.apply_install(self.candidate,self.review())['new_build'],number)
            admitted_manifest(self.private/'installation.json',runtime_factory=runtime)
            self.assertFalse((self.app.parent/u.WORK).exists())
        roots=list(self.app.parent.glob('.polyform-companion-backup-*'))
        self.assertEqual(len(roots),2)
        self.assertTrue(all(p.stat().st_mode & 0o777 == 0o700 and p.stat().st_dev==self.app.stat().st_dev for p in roots))
        self.assertEqual({(p/'rollback/previous'/self.app.name/'Contents/MacOS/studio-printer-link').read_bytes() for p in roots},
                         {b'helper old',b'helper new'})
        self.assertEqual({name:f.read_private(self.private/name) for name in self.kept},self.kept)

    def test_failed_rollback_is_not_reported_restored_and_recovery_is_repeatable(self):
        seal=self.review()
        self.services.unhealthy={self.new_build,self.old_build}
        with self.assertRaisesRegex(f.SetupError,'rollback_incomplete'):self.updater.apply_install(self.candidate,seal)
        with self.assertRaisesRegex(f.SetupError,'recovery_required'):self.review()
        self.services.unhealthy.clear()
        self.assertEqual(self.updater.recover(),'rolled_back')
        self.assertEqual(self.updater.recover(),'rolled_back')
        self.assert_untouched()
        self.services.unhealthy={self.new_build}
        with self.assertRaisesRegex(f.SetupError,'update_failed_previous_restored'):self.updater.apply_install(self.candidate,self.review())
        self.assert_untouched()

    def test_interrupted_archive_finalizes_without_reapplying(self):
        with patch.object(u.tempfile,'mkdtemp',side_effect=OSError('synthetic failure')):
            with self.assertRaisesRegex(f.SetupError,'backup_unavailable'):
                self.updater.apply_install(self.candidate,self.review())
        self.assertEqual(self.helper_text(),b'helper new')
        calls=self.services.calls[:]
        self.assertEqual(self.updater.recover(),'committed')
        self.assertEqual(self.updater.recover(),'committed')
        self.assertEqual(self.services.calls,calls)
        self.assertFalse((self.app.parent/u.WORK).exists())
        self.assertEqual(len(list(self.app.parent.glob('.polyform-companion-backup-*'))),1)


if __name__ == '__main__': unittest.main()
