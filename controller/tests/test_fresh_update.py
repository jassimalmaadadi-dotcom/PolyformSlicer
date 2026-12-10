"""In-place update of the single Companion app. Offline: fake runtime, services and copies."""
import base64
import json
import os
from pathlib import Path
import plistlib
import shutil
import tempfile
import types
import unittest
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


class UpdateFixture:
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


if __name__ == '__main__': unittest.main()
