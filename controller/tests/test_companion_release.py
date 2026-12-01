import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from controller.companion_release import seal, register
from controller.companion_update import release, canonical, UpdateError
from controller.fresh_install import LABEL,REMOTE_LABEL
class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.root=Path(self.tmp.name).resolve();self.app=self.root/'candidate'/'Companion.app';self.app.mkdir(parents=True)
        self.identity={'build_id':'a'*64,'version':'1.1 (125)','client_min':1,'client_max':2,'remote_protocol':3,'data_read_min':1,'data_read_max':1,'data_write':1}
        self.write(self.app/'companion-build.json',canonical(self.identity));self.write(self.app/'python',b'synthetic signed executable')
    def tearDown(self):self.tmp.cleanup()
    def write(self,path,raw):path.write_bytes(raw);path.chmod(0o600)
    def test_seal_and_register_prepare_usable_update_input_without_service_calls(self):
        output=self.root/'release.json';result=seal(self.app,output,'ABCDEFGHIJ',signature=lambda *args:None)
        self.assertFalse(result['service_changes']);self.assertEqual(set(release(output,lambda *args:None)[0]['components']),{LABEL,REMOTE_LABEL})
        manifest=self.root/'installation.json';self.write(manifest,canonical({'app':str(self.app),'config':str(self.root/'controller.json'),'tls_host':'synthetic.local','port':9443,'cert':str(self.root/'controller.pem'),'certificate_pin':'f'*64}))
        agents=self.root/'agents';agents.mkdir()
        for label in (LABEL,REMOTE_LABEL):self.write(agents/(label+'.plist'),plistlib.dumps({'Label':label,'ProgramArguments':[str(self.app/'python'),'-m','controller.server.native_server','--manifest',str(manifest)]}))
        registered=self.root/'updater.json';result=register(manifest,output,agents,registered,signature=lambda *args:None)
        self.assertFalse(result['service_changes']);value=json.loads(registered.read_bytes());self.assertEqual(value['data_schema'],1);self.assertEqual(value['health'][REMOTE_LABEL]['kind'],'connector_file')
    def test_unsigned_development_identity_cannot_be_release(self):
        self.identity['version']='development';self.write(self.app/'companion-build.json',canonical(self.identity))
        with self.assertRaisesRegex(UpdateError,'identity_mismatch'):seal(self.app,self.root/'release.json','ABCDEFGHIJ',signature=lambda *args:None)
if __name__=='__main__':unittest.main()
