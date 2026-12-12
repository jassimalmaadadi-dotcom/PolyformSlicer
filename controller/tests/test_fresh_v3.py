import json
from pathlib import Path
import unittest
from controller.tests import test_fresh_install as existing
from controller import fresh_install as f
from controller.prepare_setup_context import remote_pairing
class FreshV3Tests(unittest.TestCase):
    def setUp(self):
        existing.FreshInstallTests.setUp(self)
        value=json.loads(self.activation.read_bytes());value.update(schema_version=2,remote_protocol=3)
        self.activation.write_bytes(f.canonical(value))
    def test_v3_pairing_never_reuses_relay_material_at_gateway(self):
        self.installer.prepare(self.request);private=self.installer.root/'private'
        route=json.loads((private/'remote.json').read_bytes());gateway=json.loads((private/'gateway.json').read_bytes());host=json.loads((private/'host.json').read_bytes())
        self.assertEqual(route['schema_version'],3);self.assertNotEqual(route['secret'],route['relay_secret']);self.assertNotEqual(gateway['secret'],host['secret'])
        self.assertEqual(route['secret'],gateway['secret']);self.assertEqual(route['username'],gateway['username'])
        self.assertTrue((private/'host.endpoint').read_text().strip().endswith('/studio/v3/host'))
        remote_pairing(route,route['controller_address'],route['controller_certificate_sha256'],self.request['printer']['host'],self.request['printer']['serial'])
    def test_legacy_invitation_requires_explicit_upgrade(self):
        value=json.loads(self.activation.read_bytes());value['schema_version']=1;value.pop('remote_protocol');self.activation.write_bytes(f.canonical(value))
        with self.assertRaisesRegex(f.SetupError,'activation_invalid'):self.installer.prepare(self.request)
        self.assertFalse(self.installer.root.exists())
if __name__=='__main__':unittest.main()
