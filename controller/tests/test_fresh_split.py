"""First install in two halves (§3.2). Offline: fake runtime and TLS, injected randomness."""
import base64
import itertools
import json
import shutil
from pathlib import Path
import tempfile
import types
import unittest
import uuid
from controller import fresh_install as f

FILES = ('setup-intent.json', 'worker.json', 'remote.json', 'gateway.json', 'host.json', 'host.endpoint', 'installation.json',
         'Studio Companion Setup.json', 'controller.json', 'activation.json', 'identity-intent.json')


def activation_value(index=0):
    return {'schema_version': 2, 'remote_protocol': 3, 'kind': 'studio_remote_activation',
            'activation_id': str(uuid.UUID(int=0x1234 + index)), 'proxy_host': 'relay.example.com',
            'app_username': 'sr3a-' + 'abcdefghijklmnopqrstuvwxy' + 'z234567'[index], 'app_secret': ('%x' % (10 + index)) * 64,
            'host_username': 'sr3h-' + 'abcdefghijklmnopqrstuvwxy' + 'z234567'[index], 'host_secret': ('%x' % (12 + index)) * 64}


def fake_tls(private, hostname):
    cert = b'-----BEGIN CERTIFICATE-----\n' + base64.b64encode(b'synthetic-offline-DER') + b'\n-----END CERTIFICATE-----\n'
    f.write_once(private/'controller-key.pem', b'synthetic-private-key'); f.write_once(private/'controller.pem', cert); return cert


def counters():
    """Deterministic stand-ins for uuid4/token_urlsafe/token_hex."""
    numbers = itertools.count(1)
    return dict(new_uuid=lambda: uuid.UUID(int=next(numbers)),
                token_urlsafe=lambda n: (('t%041d' % next(numbers)) + 'xx')[:43],
                token_hex=lambda n: ('%0' + str(2 * n) + 'x') % (0xabc000 + next(numbers)))


class SplitInstallTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve(); self.base.chmod(0o700)
        app = f.private_dir(self.base/'Studio.app'); helper = app/'sender'; f.write_once(helper, b'synthetic signed helper')
        self.runtime = types.SimpleNamespace(app=app, helper=helper, helper_hash=f.qualified_file(helper),
                                             python=app/'python', source=app/'source', manifest_hash='a'*64)
        self.activation = activation_value()
        self.path = f.private_dir(self.base/'activation')/'activation.json'
        f.write_once(self.path, f.canonical(self.activation))
        self.printer = {'name': 'Synthetic H2C', 'host': '192.168.1.22', 'serial': 'SYNTHETIC12345'}

    def installer(self, name):
        return f.FreshInstaller(self.base/name, self.runtime, tls=fake_tls, **counters())

    def files(self, installer):
        return {name: f.read_private(installer.private/name) for name in FILES}

    def test_split_equals_single_call_byte_for_byte(self):
        single = self.installer('install')
        single.prepare({'printer': self.printer, 'hostname': 'synthetic-mac.local', 'activation_path': str(self.path)})
        a = self.files(single)
        shutil.rmtree(single.root)
        # Same folder, same injected randomness: the two halves write the same bytes.
        split = self.installer('install')
        identity = split.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        self.assertEqual(identity['printer_actions'], 0); self.assertFalse(identity['credentials_read'])
        self.assertFalse((split.private/'worker.json').exists())
        split.prepare_printer({'printer': self.printer})
        b = self.files(split)
        for name in FILES: self.assertEqual(a[name], b[name], name)

    def test_identity_gives_the_pin_before_any_printer_and_is_idempotent(self):
        installer = self.installer('one')
        first = installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        self.assertRegex(first['certificate_sha256'], '^[0-9a-f]{64}$')
        token = f.read_private(installer.private/'controller.json')
        # The stored activation is used when none is sent again.
        self.assertEqual(installer.prepare_identity({'hostname': 'synthetic-mac.local'}), first)
        self.assertEqual(f.read_private(installer.private/'controller.json'), token)
        intent = json.loads(f.read_private(installer.private/'identity-intent.json'))
        self.assertNotIn('runtime_sha256', intent); self.assertNotIn('printer', intent)
        for name in ('worker.json', 'remote.json', 'installation.json', 'setup-intent.json'):
            self.assertFalse((installer.private/name).exists())

    def test_changed_identity_inputs_are_refused(self):
        installer = self.installer('one')
        installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        # The route never changes here (only reset-activation changes it).
        with self.assertRaises(f.SetupError): installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': activation_value(1)})
        with self.assertRaises(f.SetupError): installer.prepare_identity({'hostname': 'other-mac.local', 'activation': activation_value(1)})
        # Once installed, the identity is sealed: a new host name is refused and nothing moves (R3).
        installer.prepare_printer({'printer': self.printer})
        before = self.files(installer)
        with self.assertRaises(f.SetupError): installer.prepare_identity({'hostname': 'other-mac.local', 'activation': self.activation})
        self.assertEqual(self.files(installer), before)

    def named_installer(self, name, runtime=None):
        """TLS that names the host, as the real pair does (CN and subjectAltName)."""
        def tls(private, hostname):
            if (private/'controller.pem').exists(): return f.read_private(private/'controller.pem')
            cert = (b'-----BEGIN CERTIFICATE-----\n' + base64.b64encode(b'synthetic-DER-for-' + hostname.encode()) +
                    b'\n-----END CERTIFICATE-----\n')
            f.write_once(private/'controller-key.pem', b'synthetic-key-for-' + hostname.encode()); f.write_once(private/'controller.pem', cert)
            return cert
        return f.FreshInstaller(self.base/name, runtime or self.runtime, tls=tls, **counters())

    def test_a_mac_renamed_before_the_first_pairing_gets_a_new_identity(self):
        # macOS adds "-2" to the LocalHostName by itself on a Bonjour name clash (review relay #1).
        installer = self.named_installer('one')
        first = installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        token = f.read_private(installer.private/'controller.json')
        f.private_dir(installer.private/'tls-preparing'); f.write_once(installer.private/'tls-preparing/tls-request.cnf', b'CN=synthetic-mac.local')
        # An interrupted first pairing left printer-stage records naming the old host.
        f.write_once(installer.private/'setup-intent.json', b'{"partial":true}'); f.write_once(installer.private/'gateway.json', b'{"partial":true}')
        second = installer.prepare_identity({'hostname': 'synthetic-mac-2.local'})
        self.assertNotEqual(second['certificate_sha256'], first['certificate_sha256'])
        self.assertIn(b'synthetic-mac-2.local', base64.b64decode(f.read_private(installer.private/'controller.pem').split(b'\n')[1]))
        self.assertEqual(json.loads(f.read_private(installer.private/'identity-intent.json'))['hostname'], 'synthetic-mac-2.local')
        self.assertEqual(f.read_private(installer.private/'controller.json'), token, 'The controller id and token stay')
        self.assertEqual(json.loads(f.read_private(installer.private/'activation.json')), self.activation, 'The route stays')
        for name in ('setup-intent.json', 'gateway.json', 'tls-preparing'): self.assertFalse((installer.private/name).exists(), name)
        # The same name again is a no-op; the printer half then names the new host.
        self.assertEqual(installer.prepare_identity({'hostname': 'synthetic-mac-2.local'}), second)
        installer.prepare_printer({'printer': self.printer})
        remote = json.loads(f.read_private(installer.private/'remote.json'))
        self.assertEqual(remote['controller_address'], 'https://synthetic-mac-2.local:9443')
        self.assertEqual(remote['controller_certificate_sha256'], second['certificate_sha256'])

    def test_a_moved_app_before_the_first_pairing_keeps_its_certificate(self):
        installer = self.named_installer('one')
        first = installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        moved = types.SimpleNamespace(**{**vars(self.runtime), 'app': self.base/'Moved.app'})
        again = self.named_installer('one', runtime=moved).prepare_identity({'hostname': 'synthetic-mac.local'})
        self.assertEqual(again, first)
        self.assertEqual(json.loads(f.read_private(installer.private/'identity-intent.json'))['app'], str(self.base/'Moved.app'))

    def test_reset_activation_finishes_an_identity_that_stopped_before_its_intent(self):
        installer = self.installer('one')
        # prepare-identity writes activation.json first; it stopped right after.
        f.private_dir(installer.root); f.private_dir(installer.private)
        f.write_once(installer.private/'activation.json', f.canonical(self.activation))
        new = activation_value(1)
        self.assertTrue(installer.reset_activation({'activation': new})['reset'])
        self.assertFalse((installer.private/'identity-intent.json').exists())
        installer.prepare_identity({'hostname': 'synthetic-mac.local'})
        intent = json.loads(f.read_private(installer.private/'identity-intent.json'))
        self.assertEqual(intent['activation_id'], new['activation_id'])
        self.assertEqual(json.loads(f.read_private(installer.private/'activation.json')), new)

    def test_a_reset_that_stopped_between_its_two_writes_is_finished_by_prepare_identity(self):
        installer = self.installer('one')
        installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        stale = f.read_private(installer.private/'identity-intent.json')
        installer.reset_activation({'activation': activation_value(1)})
        f.replace_private(installer.private/'identity-intent.json', stale)
        installer.prepare_identity({'hostname': 'synthetic-mac.local'})
        intent = json.loads(f.read_private(installer.private/'identity-intent.json'))
        self.assertEqual(intent['activation_id'], activation_value(1)['activation_id'])
        installer.prepare_printer({'printer': self.printer})

    def test_an_interrupted_first_pairing_for_another_printer_does_not_block_the_next(self):
        installer = self.installer('one')
        installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        original = f.write_once
        def stop_before_install(path, data):
            if Path(path).name == 'installation.json': raise OSError('synthetic interruption')
            return original(path, data)
        f.write_once = stop_before_install
        try:
            with self.assertRaises(OSError): installer.prepare_printer({'printer': self.printer})
        finally: f.write_once = original
        self.assertTrue((installer.private/'setup-intent.json').exists())
        # The router gave the printer a new address before the person tried again.
        moved = {**self.printer, 'host': '192.168.1.77'}
        self.assertTrue(installer.prepare_printer({'printer': moved})['prepared'])
        self.assertEqual(json.loads(f.read_private(installer.private/'gateway.json'))['targets'][1], '192.168.1.77:8883')
        self.assertEqual(json.loads(f.read_private(installer.private/'Studio Companion Setup.json'))['printer'], moved)
        # Once installed, another printer goes through retarget only.
        with self.assertRaises(f.SetupError): installer.prepare_printer({'printer': self.printer})

    def test_printer_without_identity_is_refused(self):
        installer = self.installer('one')
        with self.assertRaisesRegex(f.SetupError, 'identity_required'): installer.prepare_printer({'printer': self.printer})
        self.assertFalse(installer.root.exists())

    def test_inline_activation_is_validated_like_the_file(self):
        installer = self.installer('one')
        for change in ({'host_secret': 'z'*64}, {'kind': 'other'}, {'app_username': 'short'}, {'activation_id': 7},
                       {'app_secret': 'a'*64, 'host_secret': 'a'*64}):
            with self.subTest(change=change):
                with self.assertRaises((f.SetupError, ValueError, TypeError)):
                    installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': {**self.activation, **change}})
                self.assertFalse(installer.root.exists())
        with self.assertRaises(f.SetupError):
            installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation, 'printer': self.printer})
        with self.assertRaisesRegex(f.SetupError, 'activation_required'): installer.prepare_identity({'hostname': 'synthetic-mac.local'})

    def test_reset_activation_only_before_install_and_clears_partial_printer_records(self):
        installer = self.installer('one')
        installer.prepare_identity({'hostname': 'synthetic-mac.local', 'activation': self.activation})
        # An interrupted first pairing left printer-stage records with the old route.
        f.write_once(installer.private/'setup-intent.json', b'{"partial":true}')
        f.write_once(installer.private/'remote.json', b'{"partial":true}')
        token = f.read_private(installer.private/'controller.json'); cert = f.read_private(installer.private/'controller.pem')
        new = activation_value(1)
        self.assertTrue(installer.reset_activation({'activation': new})['reset'])
        self.assertEqual(json.loads(f.read_private(installer.private/'activation.json')), new)
        intent = json.loads(f.read_private(installer.private/'identity-intent.json'))
        self.assertEqual(intent['activation_id'], new['activation_id'])
        self.assertFalse((installer.private/'setup-intent.json').exists()); self.assertFalse((installer.private/'remote.json').exists())
        self.assertEqual(f.read_private(installer.private/'controller.json'), token)
        self.assertEqual(f.read_private(installer.private/'controller.pem'), cert)
        installer.prepare_printer({'printer': self.printer})
        remote = json.loads(f.read_private(installer.private/'remote.json'))
        self.assertEqual(remote['relay_username'], new['app_username'])
        with self.assertRaisesRegex(f.SetupError, 'already_installed'): installer.reset_activation({'activation': activation_value(2)})
        self.assertEqual(json.loads(f.read_private(installer.private/'activation.json')), new)

    def test_actions_are_listed_and_errors_name_no_secret(self):
        self.assertEqual(set(f.ACTIONS), {'prepare', 'prepare-identity', 'prepare-printer', 'activate', 'retarget', 'reset-activation', 'reroute'})
        for code in f.REPORTED_ERRORS: self.assertRegex(code, '^[a-z_]+$')

    def test_night_agent_definition_is_calendar_only(self):
        definitions = f.service_definitions(self.base/'root', self.runtime.helper, self.runtime.source)
        self.assertEqual(set(definitions), {f.LABEL, f.REMOTE_LABEL, f.UPDATE_LABEL})
        night = definitions[f.UPDATE_LABEL]
        self.assertEqual(night['ProgramArguments'][1:3], ['--companion-update', '--manifest'])
        self.assertFalse(night['RunAtLoad']); self.assertNotIn('KeepAlive', night)
        self.assertEqual(night['StartCalendarInterval'], {'Hour': 3, 'Minute': 30})
        # The two services are byte-for-byte what 1.0.5 wrote.
        for label in (f.LABEL, f.REMOTE_LABEL):
            self.assertEqual(definitions[label]['KeepAlive'], {'SuccessfulExit': False}); self.assertTrue(definitions[label]['RunAtLoad'])


if __name__ == '__main__': unittest.main()
