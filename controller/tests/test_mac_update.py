"""Synthetic macOS update workflow. No installed records, signatures, services or network."""
import asyncio
from datetime import datetime, timezone
import io
import json
import plistlib
import stat
import subprocess
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import zipfile

from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives import serialization

from controller import fresh_install as f, fresh_update as u, mac_update as mac, update_feed as feed
from controller.fresh_transaction import update_activity, pairing_fence
from controller.remote_websocket_connector import guarded_tunnel
from controller.server.native_server import NativeControllerHandler
from controller.tests.test_fresh_update import TEAM, UpdateFixture, make_app
from controller.tests.test_update_feed import b64, sign


ENTRY = 'Contents/Resources/FreshRuntime/source/controller/mac_update.py'


def bundle(app, number):
    (app/'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleVersion': number, 'CFBundleExecutable': 'studio-printer-link',
        'CFBundleIdentifier': mac.BUNDLE_ID, 'StudioFreshSetupAvailable': True}))
    (app/ENTRY).write_bytes(b'raise AssertionError("never run this candidate")')
    (app/'Contents/MacOS/studio-printer-link').chmod(0o755)


class MacUpdateTests(UpdateFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        bundle(self.app, '30')
        bundle(self.candidate, '31')
        self.private_records = dict(self.kept)
        for name in ['further-printers.json', 'print-printers.json',
                     'paired-device-'+'a'*64+'-ipad.json', 'paired-device-'+'a'*64+'-iphone.json']:
            f.write_once(self.private/name, f.canonical({'synthetic': name}))
        for name, value in self.updater._pairings().items():
            self.private_records[name] = bytes.fromhex(value)
        self.key = ec.generate_private_key(ec.SECP256R1())
        public = self.key.public_key().public_bytes(serialization.Encoding.X962,
                                                   serialization.PublicFormat.UncompressedPoint)
        self.enterContext(patch.object(feed, 'COMPANION_UPDATE_PUBLIC_KEY', b64(public)))
        self.download = self.enterContext(patch.object(feed, '_chunks', side_effect=self.chunks))
        self.verify = Mock()
        self.hour = 3
        self.agent = self.agents/(f.UPDATE_LABEL+'.plist')
        self.agent_bytes = self.agent.read_bytes()
        self.cache = self.private/'updates'

    def activate31(self):
        plan = self.updater.inspect_install(self.candidate)
        self.assertEqual((plan['installed_build'], plan['new_build']), ('30', '31'))
        self.assertEqual(self.updater.apply_install(self.candidate, plan['plan_sha256'])['status'], 'committed')
        self.assert_installed('31', self.new_build)
        self.services.calls.clear()

    def assert_installed(self, version, identity):
        self.assertEqual(u.install_metadata(self.updater.runtime(self.app))['number'], version)
        self.assertEqual(self.updater._build(self.updater.runtime(self.app))['build_id'], identity)
        self.assertEqual(str(self.app), json.loads(f.read_private(self.private/'installation.json'))['app'])
        self.assertEqual({name: f.read_private(self.private/name) for name in self.private_records}, self.private_records)
        self.assertEqual(self.agent_bytes, self.agent.read_bytes())
        self.assertEqual(plistlib.loads(self.agent_bytes)['StartCalendarInterval'], {'Hour': 3, 'Minute': 30})
        self.assertFalse((self.app.parent/u.WORK).exists())
        self.assertFalse(list(self.cache.glob('.unpack-*')))
        self.status['companion_build']['build_id'] = identity
        self.relay(build_id=identity)

    def offer(self, version='32', *, number=None, team=TEAM, add=lambda archive, name: None):
        app = self.base/'fixture'/f'Polyform Slicer Companion {version}.app'
        identity = make_app(app, version)
        bundle(app, number or version)
        if team != TEAM:
            (app/'Contents/Resources/FreshRuntime/manifest.json').write_bytes(f.canonical({'team': team, 'tag': version}))
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
            for path in [app, *sorted(app.rglob('*'))]:
                archive.write(path, str(path.relative_to(app.parent)))
            add(archive, app.name)
        self.archive = buffer.getvalue()
        issued = int(time.time())
        payload = dict(schema='polyform-slicer-companion-update-v1', channel='stable', platform='macos-arm64',
                       build=version, tag='v1.1.4-companion.12476', issued=issued, expires=issued+86400,
                       size=len(self.archive), sha256=f.digest(self.archive))
        self.manifest = sign(self.key, f.canonical(payload))
        return identity

    def chunks(self, url, limit):
        return [self.manifest if url.endswith('.json') else self.archive]

    def run_command(self, action):
        result = mac.run_installed(self.updater, action, source=self.app/ENTRY, verify=self.verify,
                                   now=lambda: datetime(2026, 12, 13, self.hour, 30))
        self.assertEqual(result['printer_actions'], 0)
        return result

    def test_30_to_31_then_two_verified_automatic_installs_in_original_location(self):
        self.activate31()
        self.assertTrue(self.run_command('settings')['automatic'])
        for version in ('32', '33'):
            identity = self.offer(version)
            check = self.run_command('check')
            self.assertEqual((check['status'], check['offered']), ('ready', version))
            self.assertFalse(self.services.calls)
            self.assertEqual(self.run_command('night')['status'], 'installed')
            self.assert_installed(version, identity)
            self.assertEqual([op[0] for op in self.services.calls], ['stop', 'stop', 'gone', 'start', 'start'])
            self.services.calls.clear()
        self.assertEqual(len(list(self.app.parent.glob('.polyform-companion-backup-*'))), 3)
        self.assertEqual(self.verify.call_count, 6)
        self.assertTrue(all(call.args[1] == TEAM for call in self.verify.call_args_list))
        self.assertEqual(self.run_command('night')['status'], 'current')
        self.assertFalse(self.services.calls)

    def test_off_blocks_checks_and_activation_including_manually_cached_and_midflight(self):
        self.activate31()
        self.offer()
        self.assertFalse(self.run_command('disable')['automatic'])
        self.assertEqual(self.run_command('night')['status'], 'disabled')
        self.download.assert_not_called()
        self.assertEqual(self.run_command('check')['status'], 'ready')
        self.assertFalse(self.run_command('settings')['automatic'])
        self.assertEqual(self.run_command('night')['status'], 'disabled')
        self.assertTrue(self.run_command('enable')['automatic'])
        self.hour = 5
        self.assertEqual(self.run_command('night')['status'], 'outside_night')
        self.hour = 3
        self.verify.side_effect = lambda *args: self.run_command('disable')
        self.assertEqual(self.run_command('night')['status'], 'disabled')
        self.assertFalse(self.services.calls)
        self.assert_installed('31', self.new_build)

    def test_signature_and_notarization_checked_again_after_copy_before_service_changes(self):
        self.activate31()
        self.offer()
        self.verify.side_effect = [None, subprocess.CalledProcessError(1, 'spctl')]
        self.assertEqual(self.run_command('night')['status'], 'refused')
        self.assertFalse(self.services.calls)
        self.assert_installed('31', self.new_build)

    def test_wrong_team_or_manifest_build_never_installs(self):
        self.activate31()
        for version, fields in [('32', {'team': 'ABCDE99999'}), ('33', {'number': '30'})]:
            self.offer(version, **fields)
            self.assertEqual(self.run_command('night')['status'], 'refused')
            self.assertFalse(self.services.calls)
            self.assert_installed('31', self.new_build)

    def test_unsafe_archive_rejected_even_with_valid_manifest_signature(self):
        self.activate31()
        def link(archive, name):
            entry = zipfile.ZipInfo(name+'/link')
            entry.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(entry, '../../outside')

        for number, add in enumerate([link, lambda a, n: a.writestr(n+'/../outside', b'escape'),
                                      lambda a, n: a.writestr(n+'/Contents/INFO.PLIST', b'variant'),
                                      lambda a, n: a.writestr('another.app/payload', b'other')], 32):
            self.offer(str(number), add=add)
            self.assertEqual(self.run_command('night')['status'], 'refused')
        self.assertFalse(self.services.calls)
        self.verify.assert_not_called()
        self.assert_installed('31', self.new_build)

    def test_malformed_zip_digest_and_wrong_runtime_location(self):
        self.activate31()
        self.offer()
        self.archive += b'corrupt'
        self.assertEqual(self.run_command('check')['status'], 'unavailable')
        with self.assertRaisesRegex(f.SetupError, 'installed_updater_required'):
            mac.run_installed(self.updater, 'night', source=self.candidate/ENTRY)
        self.verify.assert_not_called()
        self.assertFalse(self.services.calls)

    def test_native_verification_pins_team_developer_id_anchor_identifier_and_gatekeeper(self):
        with patch.object(subprocess, 'run') as run:
            run.return_value.stderr = b'accepted\nsource=Developer ID\n'
            with self.assertRaisesRegex(f.SetupError, 'notarization_required'):
                mac.verify_distribution(self.candidate, TEAM)
            requirement = run.call_args_list[0].args[0]
            self.assertEqual(requirement[0], '/usr/bin/codesign')
            self.assertIn('--all-architectures', requirement)
            for token in ['anchor apple generic', TEAM, mac.BUNDLE_ID, '100.6.1.13', '100.6.2.6']:
                self.assertIn(token, requirement[-2])
            self.assertEqual(run.call_args.args[0][0], '/usr/sbin/spctl')
            run.return_value.stderr = b'accepted\nsource=Notarized Developer ID\n'
            mac.verify_distribution(self.candidate, TEAM)

    def test_active_local_download_camera_pairing_or_paused_job_defers(self):
        self.activate31()
        self.offer()
        with update_activity(self.private):
            self.assertEqual(self.run_command('night')['status'], 'busy')
        with pairing_fence(self.private):
            self.assertEqual(self.run_command('night')['status'], 'busy')
        self.status['printer'] = {'observed_at': datetime.now(timezone.utc).isoformat(), 'state': 'paused'}
        self.assertEqual(self.run_command('night')['status'], 'busy')
        self.status['printer'] = None
        self.open_windows[:] = [123]
        self.assertEqual(self.run_command('night')['status'], 'window_open')
        self.open_windows.clear()
        self.assertFalse(self.services.calls)
        self.assert_installed('31', self.new_build)

    def test_request_and_camera_leases_are_held_for_the_entire_transfer(self):
        def assert_fenced():
            with self.assertRaisesRegex(f.SetupError, 'update_busy'), update_activity(self.private, exclusive=True):
                self.fail('overlapping swap')
        request = SimpleNamespace(command='GET', path='/v1/files', dispatch=Mock(side_effect=assert_fenced),
                                  respond=Mock(), server=SimpleNamespace(update_private=self.private))
        NativeControllerHandler.guarded(request)
        request.dispatch.assert_called_once()
        async def camera(reader, writer):
            await asyncio.sleep(0)
            assert_fenced()
        writer = Mock()
        tunnel = guarded_tunnel(self.private, camera)
        asyncio.run(tunnel(None, writer))
        writer.close.assert_not_called()
        with update_activity(self.private, exclusive=True):
            NativeControllerHandler.guarded(request)
            self.assertEqual(request.respond.call_args.args[0], 503)
            asyncio.run(tunnel(None, writer))
            writer.close.assert_called_once()
            request.path = '/v1/health'
            request.headers, request.client_address = {}, ('127.0.0.1', 1234)
            request.dispatch.side_effect = None
            NativeControllerHandler.guarded(request)
            self.assertEqual(request.dispatch.call_count, 2)

    def test_confirmed_primary_start_needs_a_newer_idle_report(self):
        self.activate31()
        identity = self.offer()
        self.lan.execute('ALTER TABLE lan_print_jobs ADD COLUMN updated_at REAL')
        self.lan.execute("INSERT INTO lan_print_jobs VALUES ('printing', 0, ?)", (time.time()-2,))
        self.assertEqual(self.run_command('night')['status'], 'busy')
        self.status['printer'] = {'state': 'idle', 'observed_at': datetime.fromtimestamp(time.time()-5, timezone.utc).isoformat()}
        self.assertEqual(self.run_command('night')['status'], 'busy')
        self.assertFalse(self.services.calls)
        self.status['printer']['observed_at'] = datetime.now(timezone.utc).isoformat()
        self.assertEqual(self.run_command('night')['status'], 'installed')
        self.assert_installed('32', identity)

    def test_offline_relay_must_report_expected_build_and_live_pid(self):
        self.activate31()
        service = mac.FreshServices()
        probe = {'kind': 'connector_build', 'path': str(self.private/'connector-health.json')}
        with patch.object(service, 'pid', return_value=101):
            self.assertTrue(service.probe(f.REMOTE_LABEL, self.new_build, probe))
            self.assertFalse(service.probe(f.REMOTE_LABEL, self.old_build, probe))
            self.assertFalse(service.probe(f.REMOTE_LABEL, self.new_build, dict(probe, kind='connector_file')))
            self.relay(build_id=self.new_build, updated=time.time()-120)
            self.assertFalse(service.probe(f.REMOTE_LABEL, self.new_build, probe))

    def test_night_recovery_waits_for_print_and_never_downloads_while_restoring(self):
        self.activate31()
        self.services.unhealthy = {self.new_build, self.offer()}
        self.assertEqual(self.run_command('night')['status'], 'recovery')
        self.assertIsNotNone(self.updater.transaction.open_journal())
        self.services.calls.clear()
        self.services.unhealthy.clear()
        self.download.reset_mock()
        self.status['printer'] = {'state': 'paused', 'observed_at': datetime.now(timezone.utc).isoformat()}
        self.assertEqual(self.run_command('night')['status'], 'busy')
        self.assertFalse(self.services.calls)
        self.status['printer']['state'] = 'idle'
        self.assertEqual(self.run_command('night')['status'], 'recovered')
        self.assert_installed('31', self.new_build)
        self.download.assert_not_called()
        self.assertIsNone(self.updater.transaction.open_journal())

    def test_older_directly_staged_copy_cannot_downgrade_night_path(self):
        bundle(self.candidate, '29')
        reply = self.updater.night(self.candidate, now=lambda: datetime(2026, 12, 13, 3, 30))
        self.assertEqual(reply['reason'], 'newer_build_required')
        self.assertFalse(self.services.calls)
        self.assert_installed('30', self.old_build)

    def test_failed_restart_restores_pairings_and_can_retry(self):
        self.activate31()
        next_build = self.offer()
        self.services.unhealthy.add(next_build)
        def damage(phase):
            if phase == 'health_check':
                with self.assertRaisesRegex(f.SetupError, 'update_busy'), update_activity(self.private):
                    self.fail('late admission')
                (self.private/'print-printers.json').write_bytes(b'{}')
        self.updater.fault = damage
        self.assertEqual(self.run_command('night')['status'], 'rolled_back')
        self.assert_installed('31', self.new_build)
        self.assertEqual(self.run_command('settings')['status'], 'rolled_back')
        self.services.unhealthy.clear()
        self.updater.fault = lambda phase: None
        self.assertEqual(self.run_command('night')['status'], 'installed')
        self.assert_installed('32', next_build)

    def interrupted(self, phase, command):
        # Emulate process loss: the on-disk journal survives but same-process
        # exception cleanup does not get to run.
        def interrupt(now):
            if now == phase:
                raise KeyboardInterrupt()
        with patch.object(self.updater, 'fault', side_effect=interrupt), \
             patch.object(self.updater, '_restore', side_effect=KeyboardInterrupt), \
             self.assertRaises(KeyboardInterrupt):
            command()
        if phase == 'staging':
            self.assertIsNone(self.updater.transaction.open_journal())
            self.assertTrue(self.updater.staging_claim.exists())
        else:
            self.assertEqual(self.updater.transaction.open_journal()['phase'], phase)
        self.services.calls.clear()

    def historical_modules(self):
        import os
        from pathlib import Path
        import sys
        from types import ModuleType
        # Use the historical implementation, including its old probe parser.
        # A source archive may have no git history. Never fetch a missing ref.
        legacy = {}
        for name, expected in [
            ('fresh_transaction', '03c74d5999caba4f500c0c9e1e1d0253ac621954a1eaee220a34cd145ac7558f'),
            ('fresh_update', 'f94224932d302bed223bc67dc24071e86d9c4e586c7389e9ab38cebf41fbe43d')
        ]:
            ref = 'a994bbd54938255b92cb7ea2a088adcd05578a90:controller/' + name + '.py'
            result = subprocess.run(['git', '--no-replace-objects', 'show', ref],
                                    cwd=Path(__file__).resolve().parents[2], capture_output=True, timeout=10,
                                    env=dict(os.environ, GIT_NO_LAZY_FETCH='1', GIT_ALLOW_PROTOCOL='file'))
            if result.returncode != 0:
                self.skipTest('Build 30 source history is not present')
            self.assertEqual(f.digest(result.stdout), expected)
            module = ModuleType('controller.' + name)
            module.__package__ = 'controller'
            with patch.dict(sys.modules, legacy):
                exec(compile(result.stdout, ref, 'exec'), module.__dict__)
            legacy[module.__name__] = module
        return legacy

    def test_actual_build30_recovers_disconnected_bootstrap_journal(self):
        legacy = self.historical_modules()
        plan = self.updater.inspect_install(self.candidate)
        self.interrupted('stopped', lambda: self.updater.apply_install(self.candidate, plan['plan_sha256']))
        old = legacy['controller.fresh_update']
        old_services = legacy['controller.fresh_transaction'].FreshServices()
        updater = old.FreshUpdater(self.root, self.agents, self.services, runtime=self.updater.runtime)
        self.assertIsInstance(updater.transaction, legacy['controller.fresh_transaction'].Transaction)
        original = self.services.healthy
        def healthy(builds, probes):
            self.assertEqual(probes[f.REMOTE_LABEL], {'kind': 'process_running'})
            with patch.object(old_services, 'pid', return_value=101):
                self.assertTrue(old_services.probe(f.REMOTE_LABEL, self.old_build, probes[f.REMOTE_LABEL]))
            return original(builds, probes)
        with patch.object(self.services, 'healthy', side_effect=healthy):
            self.assertEqual(updater.recover(), 'rolled_back')
        self.assert_installed('30', self.old_build)

    def test_abandoned_copy_after_manual_install_clears_without_service_restart(self):
        self.activate31()
        identity = self.offer()
        def crash(source, staged):
            staged.mkdir(mode=0o700)
            (staged/'partial').write_bytes(b'incomplete')
            raise KeyboardInterrupt()
        with patch.object(self.updater, 'copy', side_effect=crash), \
             patch.object(self.updater, '_clear_staging', side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            self.run_command('night')
        self.assertTrue(self.updater.staging_claim.exists())
        self.assertIsNone(self.updater.transaction.open_journal())
        self.assertFalse((self.app.parent/u.WORK).exists())
        self.assertEqual(self.run_command('night')['status'], 'recovered')
        self.assertFalse(self.services.calls)
        self.assert_installed('31', self.new_build)
        self.assertEqual(self.run_command('night')['status'], 'installed')
        self.assert_installed('32', identity)

    def test_interrupted_staging_claim_preserves_foreign_work_directory(self):
        self.activate31()
        self.offer()
        self.interrupted('staging', lambda: self.run_command('night'))
        work = self.app.parent/u.WORK
        work.mkdir(mode=0o700)
        data = work/'unrelated'
        data.write_bytes(b'not ours')
        self.assertEqual(self.run_command('night')['status'], 'recovery')
        self.assertEqual(data.read_bytes(), b'not ours')
        self.assertFalse(self.services.calls)

    def test_exchange_never_removes_app_and_recovers_either_side_of_manifest_rewrite(self):
        self.activate31()
        self.offer()
        original = u.atomic_rename
        exchanges = []
        def rename(source, target, *, swap=False):
            self.assertTrue((self.app/ENTRY).is_file())
            original(source, target, swap=swap)
            self.assertTrue((self.app/ENTRY).is_file())
            if swap:
                exchanges.append(u.install_metadata(self.updater.runtime(self.app))['number'])
        with patch.object(u, 'atomic_rename', side_effect=rename):
            for phase in ['stopped', 'exchanged', 'moved', 'switched']:
                with self.subTest(phase=phase):
                    self.interrupted(phase, lambda: self.run_command('night'))
                    with patch.object(self.services, 'pid', return_value=None):
                        self.assertEqual(self.run_command('night')['status'], 'recovered')
                    self.assert_installed('31', self.new_build)
                    self.assertEqual(self.updater.recover(), 'rolled_back')
        self.assertEqual(exchanges, ['32', '31'] * 3)

    def test_build30_final_roster_write_is_authoritative_and_survives_failure(self):
        last = self.private/'further-printers.json'
        original = self.services.wait_gone
        writes = iter([True, False])
        def finish():
            original()
            if next(writes):
                last.write_bytes(b'{"accepted":"during shutdown"}')
        self.private_records[last.name] = b'{"accepted":"during shutdown"}'
        self.services.unhealthy.add(self.new_build)
        plan = self.updater.inspect_install(self.candidate)
        with patch.object(self.services, 'wait_gone', side_effect=finish):
            with self.assertRaisesRegex(f.SetupError, 'previous_restored'):
                self.updater.apply_install(self.candidate, plan['plan_sha256'])
        self.assert_installed('30', self.old_build)

    def test_post_crash_pairing_is_never_overwritten_by_foreground_or_night_recovery(self):
        self.activate31()
        self.offer()
        self.interrupted('stopped', lambda: self.run_command('night'))
        record = self.private/'further-printers.json'
        record.write_bytes(b'{"accepted":"after crash"}')
        with update_activity(self.private), self.assertRaisesRegex(f.SetupError, 'update_busy'):
            self.updater.recover()
        with pairing_fence(self.private), self.assertRaisesRegex(f.SetupError, 'update_busy'):
            self.updater.recover()
        with self.assertRaisesRegex(f.SetupError, 'foreign_pairings_changed'):
            self.updater.recover()
        self.assertEqual(self.run_command('night')['status'], 'recovery')
        self.assertEqual(record.read_bytes(), b'{"accepted":"after crash"}')
        self.assertFalse(self.services.calls)

    def test_expired_or_superseded_offer_after_final_report_never_stops_services(self):
        self.activate31()
        self.offer()
        clock = SimpleNamespace(time=time.time, monotonic=time.monotonic)
        def expire():
            clock.time = lambda: time.time() + 86401
            return self.status
        def supersede():
            self.offer('33')
            self.assertEqual(feed.UpdateFeed(self.cache, 'macos-arm64', '31').check(manual=True), 'ready')
            return self.status
        for event in (expire, supersede):
            with self.subTest(event=event.__name__), patch.object(feed, 'time', clock):
                clock.time = time.time
                calls = iter([lambda: self.status, event])
                self.updater.activity.side_effect = lambda _: next(calls)()
                self.assertEqual(self.run_command('night')['status'], 'refused')
                self.assertFalse(self.services.calls)
                self.assert_installed('31', self.new_build)

    def test_final_admission_excludes_feed_publication_until_restart(self):
        self.activate31()
        self.offer()
        client = feed.UpdateFeed(self.cache, 'macos-arm64', '31')
        seen = []
        def check(phase):
            if phase in ('prepared', 'health_check'):
                seen.append(client.check(manual=True))
        with patch.object(self.updater, 'fault', side_effect=check):
            self.assertEqual(self.run_command('night')['status'], 'installed')
        self.assertEqual(seen, ['unavailable', 'unavailable'])
        self.assertEqual(client.check(manual=True), 'ready')

    def test_power_loss_immediately_after_either_exchange_uses_inode_evidence(self):
        self.activate31()
        identity = self.offer()
        original = u.atomic_rename
        for reverse in (False, True):
            with self.subTest(reverse=reverse):
                if reverse:
                    self.services.unhealthy.add(identity)
                def swap(source, target, *, swap=False):
                    original(source, target, swap=swap)
                    if swap and (u.install_metadata(self.updater.runtime(self.app))['number'] == '31') == reverse:
                        raise KeyboardInterrupt()
                with patch.object(u, 'atomic_rename', side_effect=swap), self.assertRaises(KeyboardInterrupt):
                    if reverse:
                        self.run_command('night')
                    else:
                        with patch.object(self.updater, '_restore', side_effect=KeyboardInterrupt):
                            self.run_command('night')
                phase = self.updater.transaction.open_journal()['phase']
                self.assertEqual(phase, 'rolling_back' if reverse else 'stopped')
                self.assertTrue((self.app/ENTRY).is_file())
                self.services.unhealthy.clear()
                with patch.object(self.services, 'pid', return_value=None):
                    self.assertEqual(self.run_command('night')['status'], 'recovered')
                self.assert_installed('31', self.new_build)

    def test_launch_working_directory_survives_exchange_and_late_window_close(self):
        from contextlib import chdir
        from pathlib import Path
        self.activate31()
        identity = self.offer()
        self.verify.side_effect = lambda path, _: setattr(self, 'hour', 5) if path.parent.name == 'new' else None
        self.assertEqual(self.run_command('night')['status'], 'disabled')
        self.assertFalse(self.services.calls)
        self.assert_installed('31', self.new_build)
        self.verify.side_effect = None
        self.hour = 3
        with chdir((self.app/ENTRY).parents[1]):
            self.assertEqual(self.run_command('night')['status'], 'installed')
            self.assertTrue(Path.cwd().is_dir())
            self.assertTrue((Path.cwd()/'controller'/'mac_update.py').is_file())
        self.assert_installed('32', identity)

    def test_build30_sees_no_incomplete_stage_and_preserves_conflicting_work(self):
        old = self.historical_modules()['controller.fresh_update']
        previous = old.FreshUpdater(self.root, self.agents, self.services, runtime=self.updater.runtime)
        plan = self.updater.inspect_install(self.candidate)
        def interrupt(source, target):
            target.mkdir(mode=0o700)
            (target/'incomplete').write_bytes(b'partial')
            raise KeyboardInterrupt()
        with patch.object(self.updater, 'copy', side_effect=interrupt), \
             patch.object(self.updater, '_clear_staging', side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            self.updater.apply_install(self.candidate, plan['plan_sha256'])
        self.assertFalse(self.updater.journal.exists())
        self.assertTrue(self.updater.staging_claim.exists())
        self.assertFalse((self.app.parent/u.WORK).exists())
        self.assertEqual(previous.recover(), 'no_transaction')
        work = self.app.parent/u.WORK
        work.mkdir(mode=0o700)
        file = work/'owned-by-someone-else'
        file.write_bytes(b'unrelated')
        self.assertEqual(previous.recover(), 'no_transaction')
        with self.assertRaisesRegex(f.SetupError, 'recovery_blocked'):
            self.updater.recover()
        self.assertEqual(file.read_bytes(), b'unrelated')
        self.assertFalse(self.services.calls)

    def test_foreground_recovery_blocks_new_print_and_excludes_own_window(self):
        import os
        self.activate31()
        identity = self.offer()
        self.interrupted('health_check', lambda: self.run_command('night'))
        self.status['companion_build']['build_id'] = identity
        self.relay(build_id=identity)
        self.status['printer'] = {'observed_at': datetime.now(timezone.utc).isoformat(), 'state': 'printing'}
        with self.assertRaisesRegex(f.SetupError, 'update_busy'):
            self.updater.recover()
        self.status['printer']['state'] = 'idle'
        self.jobs.execute("INSERT INTO jobs VALUES ('running')")
        with self.assertRaisesRegex(f.SetupError, 'update_busy'):
            self.updater.recover()
        self.assertFalse(self.services.calls)
        self.jobs.execute("UPDATE jobs SET state='completed'")
        self.updater.others = lambda app, owned: list({os.getpid(), os.getppid()} - set(owned))
        with self.assertRaisesRegex(f.SetupError, 'companion_window_open'):
            self.updater.recover()
        from controller.tests.test_fresh_update import CustomerInstallTests
        result, reply = CustomerInstallTests.command(self, 'recover')
        self.assertEqual((result, reply['status']), (0, 'rolled_back'))
        self.assert_installed('31', self.new_build)

    def test_relay_only_recovery_waits_for_transfers_and_uses_last_terminal_observation(self):
        self.activate31()
        identity = self.offer()
        self.lan.execute('ALTER TABLE lan_print_jobs ADD COLUMN updated_at REAL')
        self.lan.execute("INSERT INTO lan_print_jobs VALUES ('printing', 0, ?)", (time.time()-2,))
        self.status['printer'] = {'observed_at': datetime.now(timezone.utc).isoformat(), 'state': 'idle'}
        self.interrupted('health_check', lambda: self.run_command('night'))
        self.updater.activity.reset_mock()
        self.updater.activity.side_effect = AssertionError('a disconnected controller cannot answer status')
        with patch.object(self.services, 'pid', side_effect=lambda label: 101 if label == f.REMOTE_LABEL else None):
            self.relay(build_id=identity, streams=1)
            self.assertEqual(self.run_command('night')['status'], 'busy')
            self.relay(build_id=identity)
            with update_activity(self.private):
                self.assertEqual(self.run_command('night')['status'], 'busy')
            self.lan.execute("INSERT INTO lan_print_jobs VALUES ('printing', 0, ?)", (time.time()+1,))
            self.assertEqual(self.run_command('night')['status'], 'busy')
            self.lan.execute("UPDATE lan_print_jobs SET state='completed' WHERE rowid=2")
            self.jobs.execute("INSERT INTO jobs VALUES ('uploading')")
            self.assertEqual(self.run_command('night')['status'], 'busy')
            self.assertFalse(self.services.calls)
            self.jobs.execute("UPDATE jobs SET state='completed'")
            self.assertEqual(self.run_command('night')['status'], 'recovered')
        self.updater.activity.assert_not_called()
        self.assert_installed('31', self.new_build)
