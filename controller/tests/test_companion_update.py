import json
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
from controller.companion_update import Updater, UpdateError, canonical, digest, load_json

LABELS=['com.polyform.studio.controller','com.polyform.studio.remote']
class Services:
    def __init__(self): self.events=[]; self.reject=None; self.fail_start=False
    def stop(self,label): self.events.append(('stop',label))
    def start(self,label,path):
        self.events.append(('start',label))
        if self.fail_start: self.fail_start=False; raise OSError('synthetic start failure')
    def healthy(self,builds,probes):
        self.events.append(('health',dict(builds)))
        return self.reject not in builds.values()
class Crash(BaseException):pass
class UpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.root=Path(self.tmp.name).resolve();self.services=Services()
        self.old=self.release('old','a'*64);self.new=self.release('new','b'*64)
        self.config=self.root/'installation.json';self.plists={}
        for i,label in enumerate(LABELS):
            p=self.root/(label+'.plist');self.plists[label]=str(p)
            self.write(p,plistlib.dumps({'Label':label,'ProgramArguments':[str(self.root/'old'/str(i)/'Companion.app/python'),'-m','controller.server.supervised_server','--state',str(self.root/'data')],'WorkingDirectory':str(self.root/'old'/str(i)/'Companion.app')}))
        self.write(self.config,canonical({'current_release':str(self.old),'data_schema':1,'plists':self.plists,'health':{}}))
        self.data=self.root/'data';self.data.mkdir();self.write(self.data/'project.3mf',b'project identity');self.write(self.data/'ledger',b'unresolved job')
        self.before={label:Path(path).read_bytes() for label,path in self.plists.items()}
        self.m=self.manager()
    def tearDown(self):self.tmp.cleanup()
    def write(self,path,raw):path.write_bytes(raw);path.chmod(0o600)
    def manager(self,**kw): return Updater(self.config,self.root/'updates',self.services,signature=lambda *args:None,**kw)
    def release(self,name,build,write=1):
        components={}
        for i,label in enumerate(LABELS):
            root=self.root/name/str(i);app=root/'Companion.app';app.mkdir(parents=True)
            ident={'build_id':build,'version':name,'client_min':1,'client_max':2,'remote_protocol':3,'data_read_min':1,'data_read_max':2,'data_write':write}
            self.write(app/'companion-build.json',canonical(ident));self.write(app/'python',b'synthetic signed runtime '+name.encode())
            components[label]={'root':str(root),'app':str(app),'identity':ident,'files':{str(p.relative_to(root)):digest(p.read_bytes()) for p in app.iterdir()}}
        path=self.root/(name+'.json');self.write(path,canonical({'schema_version':1,'team_id':'T'*10,'components':components}));return path
    def preserved(self):
        self.assertEqual((self.data/'project.3mf').read_bytes(),b'project identity');self.assertEqual((self.data/'ledger').read_bytes(),b'unresolved job')
    def restored(self):
        self.assertEqual({label:Path(path).read_bytes() for label,path in self.plists.items()},self.before);self.preserved()
    # 11 Nov 2026: bootstrap ran 16 ms before launchd had removed the old
    # service, launchd answered 37, and a healthy update was sent back.
    def test_start_waits_until_launchd_has_removed_the_previous_registration(self):
        from types import SimpleNamespace
        from controller import companion_update as module
        calls=[];answers=iter([0,0,113])
        def run(command,**kw):
            calls.append(command[1])
            return SimpleNamespace(returncode=next(answers) if command[1]=='print' else 0)
        with patch.object(module.subprocess,'run',run),patch.object(module.time,'sleep',lambda seconds:None):
            module.LaunchAgentServices(uid=501).start(LABELS[0],'/private/x.plist')
        self.assertEqual(calls,['print','print','print','bootstrap'],'bootstrap only once the old registration is gone')
    def test_start_refuses_rather_than_race_a_registration_that_never_goes(self):
        from types import SimpleNamespace
        from controller import companion_update as module
        calls=[];clock=iter(range(0,100000,7))
        def run(command,**kw):
            calls.append(command[1]);return SimpleNamespace(returncode=0)
        with patch.object(module.subprocess,'run',run),patch.object(module.time,'sleep',lambda seconds:None),\
             patch.object(module.time,'monotonic',lambda:next(clock)):
            with self.assertRaisesRegex(UpdateError,'previous_service_still_registered'):
                module.LaunchAgentServices(uid=501).start(LABELS[0],'/private/x.plist')
        self.assertNotIn('bootstrap',calls)
    def test_a_release_listing_tens_of_thousands_of_files_is_read(self):
        # The owner's install lists about 23,000 files: 4.9 MB of JSON. The
        # same record padded past the old 4 MB limit must still be accepted,
        # and a record beyond the release limit is still refused.
        from controller import companion_update as module
        value=module.load_json(self.new.read_bytes())
        padded=self.root/'large-release.json';self.write(padded,canonical(value)+b' '*(5*1024*1024))
        bundle,seal=module.release(padded,lambda *args:None)
        self.assertEqual(set(bundle['components']),set(LABELS))
        with patch.object(module,'RELEASE_MANIFEST_LIMIT',1024):
            with self.assertRaisesRegex(module.UpdateError,'unsafe_file'):module.release(padded,lambda *args:None)
    def test_inspect_has_no_service_changes(self):
        plan,seal=self.m.inspect(self.new);self.assertEqual(self.services.events,[]);self.assertEqual(len(seal),64);self.preserved()
    def test_update_then_verified_rollback_preserves_data(self):
        self.assertEqual(self.m.apply(self.new,self.m.inspect(self.new)[1]),'committed')
        for path in self.plists.values():self.assertIn('/new/',plistlib.loads(Path(path).read_bytes())['ProgramArguments'][0])
        self.preserved();self.assertEqual(self.m.rollback(),'rolled_back');self.restored()
    def test_health_failure_restores_both_labels(self):
        self.services.reject='b'*64
        with self.assertRaisesRegex(UpdateError,'previous_restored'):self.m.apply(self.new,self.m.inspect(self.new)[1])
        self.restored();self.assertEqual(self.m.recover(),'rolled_back')
    def test_start_failure_restores_both_labels(self):
        self.services.fail_start=True
        with self.assertRaisesRegex(UpdateError,'previous_restored'):self.m.apply(self.new,self.m.inspect(self.new)[1])
        self.restored()
    def test_crash_each_transaction_boundary_recovers(self):
        for phase in ('prepared','stopping','switched','health_check'):
            with self.subTest(phase=phase):
                manager=self.manager(fault=lambda actual: (_ for _ in ()).throw(Crash()) if actual==phase else None)
                with self.assertRaises(Crash):manager.apply(self.new,manager.inspect(self.new)[1])
                self.assertEqual(self.manager().recover(),'rolled_back');self.restored()
    def test_changed_candidate_refused_before_services(self):
        _,seal=self.m.inspect(self.new);target=self.root/'new/0/Companion.app/python';target.write_bytes(b'changed')
        with self.assertRaisesRegex(UpdateError,'payload_changed'):self.m.apply(self.new,seal)
        self.assertEqual(self.services.events,[]);self.restored()
    def test_changed_plist_invalidates_review(self):
        _,seal=self.m.inspect(self.new);p=Path(self.plists[LABELS[0]]);v=plistlib.loads(p.read_bytes());v['ThrottleInterval']=99;self.write(p,plistlib.dumps(v))
        with self.assertRaisesRegex(UpdateError,'plan_changed'):self.m.apply(self.new,seal)
        self.assertEqual(self.services.events,[])
    def test_migration_and_rollback_incompatibility_refused(self):
        candidate=self.release('migration','c'*64,write=2)
        with self.assertRaisesRegex(UpdateError,'rollback_incompatible'):self.m.inspect(candidate)
        self.assertEqual(self.services.events,[])
    def test_corrupt_rollback_is_retained_and_never_executed(self):
        self.m.apply(self.new,self.m.inspect(self.new)[1]);self.services.events.clear()
        (self.root/'old/0/Companion.app/python').write_bytes(b'broken')
        with self.assertRaisesRegex(UpdateError,'payload_changed'):self.m.rollback()
        self.assertEqual(self.services.events,[]);self.preserved()
    def test_foreign_service_change_blocks_recovery(self):
        m=self.manager(fault=lambda phase: (_ for _ in ()).throw(Crash()) if phase=='switched' else None)
        with self.assertRaises(Crash):m.apply(self.new,m.inspect(self.new)[1])
        p=Path(self.plists[LABELS[0]]);self.write(p,plistlib.dumps({'Label':LABELS[0],'ProgramArguments':['/foreign']}));self.services.events.clear()
        with self.assertRaisesRegex(UpdateError,'foreign_plist'):self.m.recover()
        self.assertEqual(self.services.events,[])
    def test_signature_failure_before_services(self):
        self.m.signature=lambda *args: (_ for _ in ()).throw(UpdateError('signature'))
        with self.assertRaisesRegex(UpdateError,'signature'):self.m.inspect(self.new)
        self.assertEqual(self.services.events,[])
    def test_duplicate_nonfinite_and_nonobject_json_refused(self):
        for raw in (b'{"x":1,"x":2}',b'{"x":NaN}',b'[]'):
            with self.assertRaises(UpdateError):load_json(raw)
    def test_symlink_payload_refused(self):
        p=self.root/'new/0/Companion.app/python';p.unlink();p.symlink_to(self.root/'old/0/Companion.app/python')
        with self.assertRaisesRegex(UpdateError,'unsafe_path'):self.m.inspect(self.new)
        self.assertEqual(self.services.events,[])
    def native_fixture(self):
        private=self.root/'private';private.mkdir(mode=0o700)
        manifest_path=private/'installation.json';worker_path=private/'worker.json'
        apps=[]
        for release_path in (self.old,self.new):
            value=load_json(release_path.read_bytes());component=value['components'][LABELS[0]];app=Path(component['app']);apps.append(app)
            self.write(app/'Info.plist',plistlib.dumps({'CFBundleVersion':'1'}))
            (app/'Contents').mkdir();self.write(app/'Contents/Info.plist',plistlib.dumps({'CFBundleVersion':'1'}))
            runtime=app/'Contents/Resources/FreshRuntime';runtime.mkdir(parents=True)
            self.write(runtime/'manifest.json',canonical({'synthetic_signed_runtime':release_path.stem}))
            component['files']={str(p.relative_to(component['root'])):digest(p.read_bytes()) for p in app.rglob('*') if p.is_file()}
            value['components']={label:component for label in LABELS};self.write(release_path,canonical(value))
        old_app,new_app=apps
        worker={'expectedPrinterSerial':'SYNTHETIC12345','lan_print':{'enabled':True,'executable':str(old_app/'python'),'executable_sha256':digest((old_app/'python').read_bytes()),'root':str(old_app)}}
        self.write(worker_path,canonical(worker))
        manifest={'kind':'studio_native_lan_installation','app':str(old_app),'runtime_sha256':digest((old_app/'Contents/Resources/FreshRuntime/manifest.json').read_bytes()),'worker_config':str(worker_path),'state':str(self.data),'controller_id':'unchanged',
                  'files':{str(worker_path):{'sha256':digest(worker_path.read_bytes()),'private':True},str(old_app/'python'):{'sha256':digest((old_app/'python').read_bytes()),'private':False}}}
        self.write(manifest_path,canonical(manifest));self.write(private/'setup-intent.json',canonical({'app':str(old_app),'runtime_sha256':manifest['runtime_sha256'],'printer':'preserved'}))
        self.write(private/'Studio Companion Setup.json',canonical({'manifest':{'path':str(manifest_path),'sha256':digest(manifest_path.read_bytes())},'worker':{'path':str(worker_path),'sha256':digest(worker_path.read_bytes())},'helper':{'path':str(old_app/'python'),'sha256':digest((old_app/'python').read_bytes())}}))
        for label,path in self.plists.items():self.write(Path(path),plistlib.dumps({'Label':label,'ProgramArguments':[str(old_app/'python'),'-m','controller.server.native_server','--manifest',str(manifest_path)],'WorkingDirectory':str(old_app)}))
        self.before={label:Path(path).read_bytes() for label,path in self.plists.items()}
        before={p:p.read_bytes() for p in private.iterdir()}
        return old_app,new_app,manifest_path,worker_path,before
    def test_native_runtime_bindings_upgrade_and_rollback_together(self):
        old_app,new_app,manifest_path,worker_path,before=self.native_fixture()
        self.m.apply(self.new,self.m.inspect(self.new)[1])
        manifest=load_json(manifest_path.read_bytes());worker=load_json(worker_path.read_bytes())
        self.assertEqual(manifest['app'],str(new_app));self.assertEqual(worker['lan_print']['executable'],str(new_app/'python'))
        self.assertEqual(manifest['files'][str(worker_path)]['sha256'],digest(worker_path.read_bytes()))
        self.assertEqual(worker['expectedPrinterSerial'],'SYNTHETIC12345');self.assertEqual(manifest['state'],str(self.data))
        self.m.rollback()
        for path,raw in before.items():self.assertEqual(path.read_bytes(),raw)
        self.restored()
    def test_partial_native_configuration_write_rolls_back_all_files(self):
        from unittest.mock import patch
        from controller import companion_update as update
        old_app,new_app,manifest_path,worker_path,before=self.native_fixture();real=update.atomic;failed=False
        def injected(path,raw):
            nonlocal failed
            real(path,raw)
            if Path(path)==worker_path and not failed:failed=True;raise OSError('synthetic power loss boundary')
        plan=self.m.inspect(self.new)[1]
        with patch.object(update,'atomic',side_effect=injected):
            with self.assertRaisesRegex(UpdateError,'previous_restored'):self.m.apply(self.new,plan)
        for path,raw in before.items():self.assertEqual(path.read_bytes(),raw)
        self.restored()
if __name__=='__main__':unittest.main()
