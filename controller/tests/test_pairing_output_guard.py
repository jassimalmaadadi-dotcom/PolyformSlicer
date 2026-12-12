import contextlib, hashlib, importlib.util, io, json, os, pathlib, plistlib, ssl, subprocess, tempfile, unittest
from unittest.mock import patch
SOURCE = pathlib.Path(os.environ.get('PAIRING_GUARD_SOURCE', pathlib.Path(__file__).resolve().parents[1]/'cloudflare/prepare_pairing.py'))
spec = importlib.util.spec_from_file_location('subject', SOURCE)
subject = importlib.util.module_from_spec(spec); spec.loader.exec_module(subject)
class PairingOutputGuardTests(unittest.TestCase):
    def seed(self, base):
        (base/'worker.json').write_text(json.dumps({'expectedPrinterSerial':'synthetic-fixture'}))
        # The v3 pairing carries the Mac's pinned certificate, so the fixture needs a real one.
        subprocess.run(['/usr/bin/openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1','-subj','/CN=synthetic-fixture',
                        '-keyout',str(base/'key.pem'),'-out',str(base/'cert.pem')],check=True,capture_output=True,timeout=30)
        for name in ('cert.pem','key.pem'): os.chmod(base/name,0o600)
        pin=hashlib.sha256(ssl.PEM_cert_to_DER_cert((base/'cert.pem').read_text())).hexdigest()
        (base/'manifest.json').write_text(json.dumps({'worker_config':str(base/'worker.json'),'tls_host':'127.0.0.1','port':8443,'bind':'127.0.0.1',
            'cert':str(base/'cert.pem'),'key':str(base/'key.pem'),'certificate_pin':pin}))
        (base/'printer.json').write_text(json.dumps({'serial':'synthetic-fixture','host':'127.0.0.1'}))
        return base/'manifest.json',base/'printer.json','synthetic-fixture.example.workers.dev',base/'output'
    def test_unencrypted_output_refused_before_any_credential_file(self):
        with tempfile.TemporaryDirectory() as folder:
            args=self.seed(pathlib.Path(folder).resolve())
            with patch.object(subject,'_encrypted_destination',return_value=False), self.assertRaisesRegex(ValueError,'unencrypted_output_volume'):
                subject.prepare(*args)
            self.assertFalse(args[3].exists())
    def test_encrypted_fixture_output_preserves_private_file_modes(self):
        with tempfile.TemporaryDirectory() as folder,contextlib.redirect_stdout(io.StringIO()):
            args=self.seed(pathlib.Path(folder).resolve())
            with patch.object(subject,'_encrypted_destination',return_value=True):subject.prepare(*args)
            self.assertEqual(sorted(p.name for p in args[3].iterdir()),['Studio Remote Pairing.json','controller-key.pem','controller.pem',
                'edge-secrets.json','gateway.json','host.endpoint','host.json'])
            self.assertEqual(args[3].stat().st_mode&0o777,0o700)
            self.assertTrue(all(p.stat().st_mode&0o777==0o600 for p in args[3].iterdir()))
    def probe(self, value):
        with tempfile.TemporaryDirectory() as folder,patch.object(subject.subprocess,'check_output',side_effect=['Filesystem 512-blocks Used Available Capacity Mounted on\n/dev/disk99s1 1 1 0 100% /Volumes/Fixture With Space\n',plistlib.dumps(value)]):
            return subject._encrypted_destination(pathlib.Path(folder)/'output')
    def test_encrypted_apfs_volume_allowed(self):self.assertTrue(self.probe({'Encryption':True,'EncryptionThisVolumeProper':True,'FileVault':False}))
    def test_filevault_data_allowed(self):self.assertTrue(self.probe({'Encryption':True,'FileVault':True}))
    def test_unencrypted_and_unknown_volume_refused(self):
        for info in [[],{},{'Encryption':False},{'Encryption':True}]:self.assertFalse(self.probe(info))
    def test_failed_volume_inspection_refused(self):
        with tempfile.TemporaryDirectory() as folder,patch.object(subject.subprocess,'check_output',side_effect=OSError('synthetic')):
            self.assertFalse(subject._encrypted_destination(pathlib.Path(folder)/'output'))
if __name__=='__main__':unittest.main()
