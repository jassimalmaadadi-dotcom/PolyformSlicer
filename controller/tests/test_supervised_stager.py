import json
from pathlib import Path
import plistlib
import unittest
import sqlite3
from types import SimpleNamespace
from unittest.mock import patch
from controller.tests.test_supervised_update import Fixture, write
from controller import stage_supervised_update as staging
from controller import companion_supervised_update as update
from controller.companion_update import digest, UpdateError

class SupervisedStagerTests(unittest.TestCase):
    def setUp(self):
        self.f=Fixture();self.source=self.f.root/'source';self.pairing=self.f.root/'pairing';self.pairing.mkdir(mode=0o700)
        self.output=self.f.root/'fresh-signed-stage';self.calls=[]
        old_runtime=self.f.old_app/'Contents/Resources/controller-runtime'
        write(self.f.old_app/'Contents/Info.plist',plistlib.dumps({'CFBundleIdentifier':'com.polyform.studio-controller-worker','CFBundleExecutable':'studio-ax-worker','CFBundlePackageType':'APPL'}))
        write(old_runtime/'python/lib/python3.12/stdlib.py',b'# owned synthetic stdlib')
        # The remote venv differs from the supervised app's bundled Python.
        remote_python=write(self.f.old/'remote-python/bin/python',b'synthetic remote python')
        site=self.f.old/'remote-python/lib/python3.12/site-packages'
        write(site/'websockets/__init__.py',b'__version__="17.2"')
        write(self.f.old/'remote-python/pyvenv.cfg',b'include-system-site-packages = false\n')
        job=self.f.jobs[update.REMOTE];job['program_arguments'][0]=str(remote_python);job['working_directory']=str(self.f.old/'remote-source')
        write(self.f.old/'remote-source/controller/module.py',b'# old connector')
        old_remote=plistlib.loads(Path(job['rollback_plist']).read_bytes());old_remote['ProgramArguments'][0]=str(remote_python)
        old_remote['WorkingDirectory']=job['working_directory']
        for name in ('plist','rollback_plist'):write(job[name],plistlib.dumps(old_remote))
        gateway=write(job['program_arguments'][4],{'secret':'old-gateway','targets':['127.0.0.1:9443']})
        write(job['program_arguments'][6],{'secret':'old-host'})
        for key,value in [('cert',b'synthetic certificate'),('key',b'synthetic private key'),('config',b'{"controller_id":"same-controller"}')]:write(self.f.old_data[key],value)
        self.f.old_data['files']={str(p):{'sha256':digest(p.read_bytes()),'private':p in [self.f.old_worker]} for p in self.f.old_app.rglob('*') if p.is_file()}
        self.f.old_data['files'][str(self.f.old_worker)]={'sha256':digest(self.f.old_worker.read_bytes()),'private':True}
        write(self.f.old_manifest,self.f.old_data)
        for name in ('diagnostic_log.py','remote_access.py','remote_websocket.py','remote_websocket_connector.py','websocket_flow.py','lifecycle.py','remote_gateway_tls.py','companion_identity.py','companion_update.py'):
            write(self.source/'controller'/name,b'# reviewed synthetic source\n')
        write(self.source/'controller/server/service.py',b'# reviewed synthetic server with build identity\n')
        write(self.source/'controller/server/supervised_server.py',b'from . import service\nfrom controller import companion_identity\n')
        for name in ('companion_supervised_update','stage_supervised_update','companion_legacy_migration','companion_release'):
            write(self.source/'controller'/(name+'.py'),b'# signed update CLI fixture\n')
        imports='\n'.join('from . import '+name[:-3] for name in ('diagnostic_log.py','remote_access.py','remote_websocket.py','websocket_flow.py','lifecycle.py','remote_gateway_tls.py','companion_identity.py','companion_update.py'))+'\n'
        write(self.source/'controller/remote_websocket_connector.py',imports.encode())
        write(self.pairing/'gateway.json',{'secret':'new-gateway','targets':['127.0.0.1:9443']});write(self.pairing/'host.json',{'secret':'new-host'})
        write(self.pairing/'host.endpoint',b'wss://relay.invalid/studio/v3/host\n')
        write(self.pairing/'edge-secrets.json',{'APP_AUTH_V3':'Basic synthetic-app','HOST_AUTH_V3':'Basic synthetic-host','LEGACY_DISABLED':'true'})
        write(self.pairing/'controller.pem',Path(self.f.old_data['cert']).read_bytes());write(self.pairing/'controller-key.pem',Path(self.f.old_data['key']).read_bytes())
    def stage(self):
        with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
            return staging.stage(self.f.packet,'c'*64,self.source,self.pairing,self.output,'Synthetic Identity','T'*10,'1.2.0',
                runner=lambda command,**kw:self.calls.append(command),signature=lambda app,team:None)
    def test_stage_builds_current_supervised_and_v3_connector_without_live_writes(self):
        preserved={str(p):p.read_bytes() for p in self.f.old.rglob('*') if p.is_file()}
        for job in self.f.jobs.values():preserved[job['plist']]=Path(job['plist']).read_bytes()
        result=self.stage();self.assertFalse(result['service_changes']);self.assertFalse(result['runtime_qualified'])
        spec=json.loads(Path(result['candidate']).read_bytes());qualified=json.loads(Path(spec['release']).read_bytes())
        self.assertEqual(set(qualified['components']),{update.CONTROLLER,update.REMOTE})
        self.assertEqual({x['identity']['version'] for x in qualified['components'].values()},{'1.2.0'})
        self.assertEqual({x['identity']['remote_protocol'] for x in qualified['components'].values()},{3})
        self.assertTrue(all(Path(p).read_bytes()==raw for p,raw in preserved.items()))
        self.assertTrue(all(command[0]=='/usr/bin/codesign' for command in self.calls))
        manifest=json.loads(Path(spec['controller_manifest']).read_bytes())
        self.assertEqual(manifest['state'],self.f.old_data['state']);self.assertEqual(manifest['config'],self.f.old_data['config'])
        self.assertEqual(manifest['actuation_policy'],'paired_print_and_motion')
        self.assertEqual(json.loads((self.output/'private/remote/edge-secrets-migration.json').read_bytes())['LEGACY_DISABLED'],'false')
        self.assertEqual(json.loads((self.pairing/'edge-secrets.json').read_bytes())['LEGACY_DISABLED'],'true')
        self.assertTrue(any(p.endswith('/companion-build.json') for p in manifest['source_files']))
        self.assertTrue(any(p.endswith('/companion_supervised_update.py') for p in manifest['source_files']))
        self.assertTrue(any(p.endswith('/stage_supervised_update.py') for p in manifest['source_files']))
        update.candidate(Path(result['candidate']),self.f.baseline,signature=lambda app,team:None)
        installed={'jobs':{}}
        for label,path in spec['plists'].items():
            plist=plistlib.loads(Path(path).read_bytes());installed['jobs'][label]={'program_arguments':plist['ProgramArguments'],'working_directory':plist['WorkingDirectory']}
        closure=update.remote_closure(installed)
        self.assertTrue(any(path.endswith('websockets/__init__.py') for path in closure['files']))
        self.assertFalse(any(path.endswith('pyvenv.cfg') for path in closure['files']))
    # The owner's transition (10 Nov 2026): update the Mac and keep its pairing.
    def retained(self):
        live=self.retained_fixture()
        with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
            return live,staging.stage(self.f.packet,'c'*64,self.source,None,self.output,'Synthetic Identity','T'*10,'1.2.0',
                runner=lambda command,**kw:self.calls.append(command),signature=lambda app,team:None,retain_pairing=True)
    def retained_fixture(self):
        live=Path(self.f.jobs[update.REMOTE]['program_arguments'][6]).parent
        self.assertEqual(Path(self.f.jobs[update.REMOTE]['program_arguments'][4]),live/'gateway.json')
        write(live/'host.endpoint',b'wss://relay.invalid/studio/v1/host\n')
        write(live/'direct-cert.pem',b'synthetic direct certificate');write(live/'direct-key.pem',b'synthetic direct key')
        site=self.f.old/'remote-python/lib/python3.12/site-packages'
        write(site/'aioquic/__init__.py',b'# direct link dependency');write(site/'typing_extensions.py',b'# single-file dependency')
        write(site/'pip/__init__.py',b'# installer, never copied');write(site/'__pycache__/x.pyc',b'cache')
        # The host's own Python already carries cffi: identical in both places.
        bundled=self.f.old_app/'Contents/Resources/controller-runtime/python/lib/python3.12/site-packages'
        for root in (site,bundled):write(root/'cffi/__init__.py',b'__version__="2.1.1"')
        self.f.old_data['files']={str(p):{'sha256':digest(p.read_bytes()),'private':p in [self.f.old_worker]} for p in self.f.old_app.rglob('*') if p.is_file()}
        self.f.old_data['files'][str(self.f.old_worker)]={'sha256':digest(self.f.old_worker.read_bytes()),'private':True}
        write(self.f.old_manifest,self.f.old_data)
        return live
    def test_retained_pairing_copies_the_live_pairing_exactly_and_needs_no_edge_input(self):
        self.retained_fixture()
        preserved={str(p):p.read_bytes() for p in self.f.old.rglob('*') if p.is_file()}
        live,result=self.retained();spec=json.loads(Path(result['candidate']).read_bytes())
        self.assertEqual(spec['rollback_protocol'],'original_pairing_retained');self.assertFalse(result['service_changes'])
        remote=self.output/'private/remote'
        for name in ('gateway.json','host.json','host.endpoint','direct-cert.pem','direct-key.pem'):
            self.assertEqual((remote/name).read_bytes(),(live/name).read_bytes(),name)
        self.assertFalse((remote/'edge-secrets-migration.json').exists());self.assertFalse((remote/'controller.pem').exists())
        self.assertTrue(all(Path(p).read_bytes()==raw for p,raw in preserved.items()),'The live installation is only read')
        packages=self.output/'StudioRemoteRuntime.app/Contents/Resources/controller-runtime/python/lib/python3.12/site-packages'
        self.assertTrue((packages/'websockets/__init__.py').is_file() and (packages/'aioquic/__init__.py').is_file() and (packages/'typing_extensions.py').is_file())
        self.assertFalse((packages/'pip').exists() or (packages/'__pycache__').exists())
        plist=plistlib.loads(Path(spec['plists'][update.REMOTE]).read_bytes())
        self.assertEqual(plist['ProgramArguments'][4],str(remote/'gateway.json'));self.assertEqual(plist['ProgramArguments'][6],str(remote/'host.json'))
        update.candidate(Path(result['candidate']),self.f.baseline,signature=lambda app,team:None)
        gates=json.loads((self.output/'preparation.json').read_bytes())['required_gates']
        self.assertIn('original pairing retained: relay and iPad unchanged',gates)
    def test_retained_pairing_keeps_the_hosts_own_copy_of_a_shared_dependency(self):
        bundled=self.f.old_app/'Contents/Resources/controller-runtime/python/lib/python3.12/site-packages'
        site=self.f.old/'remote-python/lib/python3.12/site-packages'
        self.retained_fixture()
        # Same package, different bytes (the host's compiled files are signed).
        write(site/'cffi/__init__.py',b'# venv build');write(bundled/'cffi/__init__.py',b'# signed host build')
        self.f.old_data['files'][str(bundled/'cffi/__init__.py')]={'sha256':digest(b'# signed host build'),'private':False}
        write(self.f.old_manifest,self.f.old_data)
        with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
            staging.stage(self.f.packet,'c'*64,self.source,None,self.output,'Synthetic Identity','T'*10,'1.2.0',
                runner=lambda command,**kw:None,signature=lambda app,team:None,retain_pairing=True)
        packages=self.output/'StudioRemoteRuntime.app/Contents/Resources/controller-runtime/python/lib/python3.12/site-packages'
        self.assertEqual((packages/'cffi/__init__.py').read_bytes(),b'# signed host build','Nothing from the venv overwrites host code')
        self.assertEqual(json.loads((self.output/'preparation.json').read_bytes())['host_dependencies_kept'],['cffi'])
    def test_retained_pairing_refuses_a_live_pairing_that_is_not_the_original_route(self):
        live=Path(self.f.jobs[update.REMOTE]['program_arguments'][6]).parent
        write(live/'host.endpoint',b'wss://relay.invalid/studio/v3/host\n')
        with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
            with self.assertRaisesRegex(UpdateError,'original_pairing_required'):
                staging.stage(self.f.packet,'c'*64,self.source,None,self.output,'Synthetic Identity','T'*10,'1.2.0',
                    runner=lambda command,**kw:None,signature=lambda app,team:None,retain_pairing=True)
        self.assertFalse(self.output.exists(),'Refused before anything is written')
    def test_pairing_source_must_be_exactly_one_of_fresh_or_retained(self):
        for pairing,retain in ((self.pairing,True),(None,False)):
            with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
                with self.assertRaisesRegex(UpdateError,'pairing_source_ambiguous'):
                    staging.stage(self.f.packet,'c'*64,self.source,pairing,self.output,'Synthetic Identity','T'*10,'1.2.0',
                        runner=lambda command,**kw:None,signature=lambda app,team:None,retain_pairing=retain)
    def test_candidate_refuses_a_retained_pairing_that_differs_from_the_live_one(self):
        live,result=self.retained();candidate_path=Path(result['candidate'])
        # The live pairing changes after staging (for example the Mac was paired again): the candidate is stale.
        write(live/'gateway.json',{'secret':'paired-again','targets':['127.0.0.1:9443']})
        with self.assertRaisesRegex(UpdateError,'retained_pairing_changed'):
            update.candidate(candidate_path,self.f.baseline,signature=lambda app,team:None)
    def test_candidate_refuses_edge_input_beside_a_retained_pairing(self):
        live,result=self.retained();spec=json.loads(Path(result['candidate']).read_bytes())
        (self.output/'private/remote/edge-secrets-migration.json').write_bytes(b'{}')
        with self.assertRaisesRegex(UpdateError,'retained_pairing_carries_no_edge_input|candidate_private_input_changed'):
            update.candidate(Path(result['candidate']),self.f.baseline,signature=lambda app,team:None)
    # The vendor updated the plugin the status bridge loads (owner's OK, 11 Nov 2026).
    def bridge_fixture(self):
        """A configured bridge whose plugin the vendor replaced after it was pinned."""
        self.retained_fixture()
        helper=write(self.f.root/'bridge/bin/bridge-helper',b'qualified bridge helper');write(self.f.root/'bridge/cert/slicer.cer',b'public')
        plugin=write(self.f.root/'vendor/plugins/libvendor_networking.dylib',b'vendor plugin, October')
        worker=json.loads(self.f.old_worker.read_bytes())
        worker['bambu_bridge']={'executable':str(helper),'executable_sha256':digest(helper.read_bytes()),'plugin':str(plugin),
                                'plugin_sha256':digest(plugin.read_bytes()),'root':str(self.f.root/'bridge'),'cert_dir':str(self.f.root/'bridge/cert')}
        write(self.f.old_worker,worker)
        self.f.old_data['files'][str(self.f.old_worker)]['sha256']=digest(self.f.old_worker.read_bytes());write(self.f.old_manifest,self.f.old_data)
        write(plugin,b'vendor plugin, November')
        return plugin,worker['bambu_bridge']
    def accept(self,sha,team='S'*10,signature=None):
        self.signed=[]
        with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
            return staging.stage(self.f.packet,'c'*64,self.source,None,self.output,'Synthetic Identity','T'*10,'1.2.0',
                runner=lambda command,**kw:None,signature=signature or (lambda app,team:self.signed.append((str(app),team))),
                retain_pairing=True,accept_bridge_plugin=(sha,team))
    def test_accepting_the_vendors_updated_plugin_changes_that_fingerprint_and_nothing_else(self):
        plugin,old_bridge=self.bridge_fixture();sha=digest(plugin.read_bytes())
        result=self.accept(sha);spec=json.loads(Path(result['candidate']).read_bytes())
        self.assertEqual(spec['bridge_plugin_accepted'],{'sha256':sha,'previous_sha256':old_bridge['plugin_sha256'],'team':'S'*10})
        self.assertIn((str(plugin.resolve()),'S'*10),self.signed,"The plugin's signature is checked against the named developer")
        worker=json.loads(Path(json.loads(Path(spec['controller_manifest']).read_bytes())['worker_config']).read_bytes())
        self.assertEqual(worker['bambu_bridge'],{**old_bridge,'plugin_sha256':sha})
        self.assertEqual(json.loads((self.output/'preparation.json').read_bytes())['bridge_plugin_accepted']['sha256'],sha)
        checked=[]
        update.candidate(Path(result['candidate']),self.f.baseline,signature=lambda app,team:checked.append((str(app),team)))
        self.assertIn((str(plugin.resolve()),'S'*10),checked,'The updater checks the signature again before any switch')
    def test_acceptance_follows_a_linked_vendor_folder_and_keeps_the_configured_path(self):
        plugin,old_bridge=self.bridge_fixture();sha=digest(plugin.read_bytes())
        # The vendor application's data folder is a link to another disk.
        linked=self.f.root/'vendor-link';linked.symlink_to(plugin.parent.parent,target_is_directory=True)
        through=linked/'plugins'/plugin.name
        worker=json.loads(self.f.old_worker.read_bytes());worker['bambu_bridge']['plugin']=str(through);write(self.f.old_worker,worker)
        self.f.old_data['files'][str(self.f.old_worker)]['sha256']=digest(self.f.old_worker.read_bytes());write(self.f.old_manifest,self.f.old_data)
        result=self.accept(sha);spec=json.loads(Path(result['candidate']).read_bytes())
        self.assertIn((str(plugin.resolve()),'S'*10),self.signed,'The signature is checked on the file the link leads to')
        staged=json.loads(Path(json.loads(Path(spec['controller_manifest']).read_bytes())['worker_config']).read_bytes())
        self.assertEqual(staged['bambu_bridge']['plugin'],str(through),'The configured path is not rewritten')
        self.assertEqual(staged['bambu_bridge']['plugin_sha256'],sha)
        update.candidate(Path(result['candidate']),self.f.baseline,signature=lambda app,team:None)
    def test_without_acceptance_a_replaced_plugin_keeps_its_old_fingerprint(self):
        plugin,old_bridge=self.bridge_fixture()
        with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
            result=staging.stage(self.f.packet,'c'*64,self.source,None,self.output,'Synthetic Identity','T'*10,'1.2.0',
                runner=lambda command,**kw:None,signature=lambda app,team:None,retain_pairing=True)
        spec=json.loads(Path(result['candidate']).read_bytes());self.assertNotIn('bridge_plugin_accepted',spec)
        worker=json.loads(Path(json.loads(Path(spec['controller_manifest']).read_bytes())['worker_config']).read_bytes())
        self.assertEqual(worker['bambu_bridge'],old_bridge,'The bridge stays refused until someone accepts the new bytes')
    def test_acceptance_refuses_bytes_other_than_the_reviewed_ones(self):
        self.bridge_fixture()
        with self.assertRaisesRegex(UpdateError,'bridge_plugin_differs_from_reviewed'):self.accept('d'*64)
        self.assertFalse(self.output.exists(),'Refused before anything is written')
    def test_acceptance_refuses_a_plugin_the_named_developer_did_not_sign(self):
        plugin,_=self.bridge_fixture()
        def signature(app,team):
            if str(app)==str(plugin.resolve()):raise staging.subprocess.CalledProcessError(1,'codesign')
        with self.assertRaisesRegex(UpdateError,'bridge_plugin_signature_invalid'):self.accept(digest(plugin.read_bytes()),signature=signature)
        self.assertFalse(self.output.exists(),'Refused before anything is written')
    def test_acceptance_refuses_the_fingerprint_already_in_force_and_a_missing_bridge(self):
        plugin,old_bridge=self.bridge_fixture()
        with self.assertRaisesRegex(UpdateError,'bridge_plugin_already_accepted'):self.accept(old_bridge['plugin_sha256'])
        worker=json.loads(self.f.old_worker.read_bytes());del worker['bambu_bridge'];write(self.f.old_worker,worker)
        self.f.old_data['files'][str(self.f.old_worker)]['sha256']=digest(self.f.old_worker.read_bytes());write(self.f.old_manifest,self.f.old_data)
        with self.assertRaisesRegex(UpdateError,'bridge_plugin_acceptance_invalid'):self.accept(digest(plugin.read_bytes()))
    def test_candidate_rechecks_the_accepted_plugin_and_refuses_a_later_change(self):
        plugin,_=self.bridge_fixture();result=self.accept(digest(plugin.read_bytes()))
        write(plugin,b'vendor plugin, December')
        with self.assertRaisesRegex(UpdateError,'bridge_plugin_changed_since_review'):
            update.candidate(Path(result['candidate']),self.f.baseline,signature=lambda app,team:None)
    def test_candidate_refuses_a_new_fingerprint_that_carries_no_acceptance_record(self):
        plugin,_=self.bridge_fixture();result=self.accept(digest(plugin.read_bytes()));path=Path(result['candidate'])
        spec=json.loads(path.read_bytes());del spec['bridge_plugin_accepted'];write(path,spec)
        with self.assertRaisesRegex(UpdateError,'worker_policy_or_printer_changed'):
            update.candidate(path,self.f.baseline,signature=lambda app,team:None)
    def test_candidate_refuses_an_acceptance_record_that_does_not_match_the_worker(self):
        plugin,_=self.bridge_fixture();result=self.accept(digest(plugin.read_bytes()));path=Path(result['candidate'])
        spec=json.loads(path.read_bytes());spec['bridge_plugin_accepted']['previous_sha256']='e'*64;write(path,spec)
        with self.assertRaisesRegex(UpdateError,'bridge_plugin_acceptance_mismatch'):
            update.candidate(path,self.f.baseline,signature=lambda app,team:None)
    def test_nested_helper_in_old_app_keeps_its_exact_path_and_policy_seal(self):
        helper=write(self.f.old_app/'Contents/Resources/qualified-report-helper',b'old qualified helper')
        worker=json.loads(self.f.old_worker.read_bytes());worker['reports']={'enabled':True,'executable':str(helper),'executable_sha256':digest(helper.read_bytes())}
        write(self.f.old_worker,worker)
        self.f.old_data['files'][str(helper)]={'sha256':digest(helper.read_bytes()),'private':False}
        self.f.old_data['files'][str(self.f.old_worker)]['sha256']=digest(self.f.old_worker.read_bytes());write(self.f.old_manifest,self.f.old_data)
        result=self.stage();descriptor=json.loads(Path(result['candidate']).read_bytes());manifest=json.loads(Path(descriptor['controller_manifest']).read_bytes())
        current_worker=json.loads(Path(manifest['worker_config']).read_bytes())
        self.assertEqual(current_worker['reports'],worker['reports']);self.assertEqual(manifest['files'][str(helper)]['sha256'],digest(helper.read_bytes()))
        self.assertTrue(helper.is_file())

    def test_real_snapshot_rebaseline_accepts_staged_layout_and_next_candidate(self):
        from controller import companion_legacy_migration as legacy
        home=self.f.root/'SyntheticHome';runtime_root=home/'Library/Application Support/Polyform Studio Controller'
        runtime_root.mkdir(parents=True);self.output=runtime_root/'managed-one'
        self.f.old_data.update(bind='127.0.0.1',port=9443,tls_host='synthetic.local')
        write(self.f.old_manifest,self.f.old_data)
        first=self.stage();descriptor=json.loads(Path(first['candidate']).read_bytes())
        agents=home/'Library/LaunchAgents';agents.mkdir(parents=True)
        for label,path in descriptor['plists'].items():write(agents/(label+'.plist'),Path(path).read_bytes())
        def runner(command,**kwargs):
            if command[0]=='/bin/launchctl':
                label=command[-1].split('/')[-1];path=agents/(label+'.plist');plist=plistlib.loads(path.read_bytes());args=plist['ProgramArguments']
                text='path = '+str(path)+'\nprogram = '+args[0]+'\npid = 123\nstate = running\narguments = {\n'+'\n'.join(args)+'\n}\n'
                return SimpleNamespace(returncode=0,stdout=text,stderr='')
            return SimpleNamespace(returncode=0,stdout='',stderr='Identifier=synthetic\nTeamIdentifier='+('T'*10)+'\nCDHash='+('a'*40)+'\n')
        packet=self.f.root/'actual-snapshot-two';result=legacy.snapshot(home,packet,runner=runner)
        self.assertTrue(result['signatures_verified']);self.assertEqual(result['manifest_mismatches'],0)
        self.assertTrue(legacy.verify(packet,result['baseline_sha256'],runner=runner)['baseline_unchanged'])
        current=json.loads((packet/'baseline.json').read_bytes());closure=update.remote_closure(current)
        self.assertEqual(closure['layout'],'signed_standalone');update.check_closure(closure)
        second=runtime_root/'managed-two'
        with patch.object(staging,'baseline',return_value=current):
            staged=staging.stage(packet,result['baseline_sha256'],self.source,self.pairing,second,'Synthetic Identity','T'*10,'1.3.0',
                    runner=lambda command,**kw:None,signature=lambda app,team:None)
        self.assertTrue(staged['staged']);update.candidate(Path(staged['candidate']),current,signature=lambda app,team:None)
        self.assertTrue(Path(first['candidate']).is_file())
    def test_stage_refuses_output_outside_rebaselinable_runtime_root(self):
        self.output=self.f.root.parent/('foreign-'+self.f.root.name)
        with self.assertRaisesRegex(UpdateError,'rebaselinable_runtime'):self.stage()
        self.assertFalse(self.output.exists())

    def test_stage_refuses_different_controller_certificate_before_any_copy(self):
        write(self.pairing/'controller.pem',b'other certificate')
        with self.assertRaisesRegex(UpdateError,'identity_changed'):self.stage()
        self.assertFalse(self.output.exists());self.assertEqual(self.calls,[])
    def test_stage_refuses_changed_target_set_before_any_copy(self):
        write(self.pairing/'gateway.json',{'secret':'new-gateway','targets':['192.0.2.1:9443']})
        with self.assertRaisesRegex(UpdateError,'targets_or_credentials_invalid'):self.stage()
        self.assertFalse(self.output.exists())
    def test_stage_materializes_internal_python_links_in_new_copy(self):
        alias=self.f.old_app/'Contents/Resources/controller-runtime/python/bin/python3';alias.symlink_to('python3.12')
        self.stage();self.assertTrue(alias.is_symlink())
        copied=self.output/'StudioControllerWorker.app/Contents/Resources/controller-runtime/python/bin/python3'
        self.assertTrue(copied.is_file());self.assertFalse(copied.is_symlink())
    def test_stage_refuses_external_python_link(self):
        alias=self.f.old_app/'Contents/Resources/controller-runtime/python/bin/foreign';alias.symlink_to('/usr/bin/true')
        with self.assertRaisesRegex(UpdateError,'external_runtime_link'):self.stage()
        self.assertEqual(self.calls,[])
    def test_stage_keeps_failed_candidate_for_review(self):
        with patch.object(staging,'baseline',return_value=self.f.baseline),patch.object(staging,'remote_closure',return_value={}):
            with self.assertRaisesRegex(RuntimeError,'signing refused'):
                staging.stage(self.f.packet,'c'*64,self.source,self.pairing,self.output,'Synthetic Identity','T'*10,'1.2.0',
                    runner=lambda *args,**kwargs:(_ for _ in ()).throw(RuntimeError('signing refused')),signature=lambda app,team:None)
        self.assertTrue(self.output.is_dir());self.assertTrue(self.f.old_app.is_dir())

class MacProcessAdapterTests(unittest.TestCase):
    def test_production_adapter_uses_existing_policy_identity_and_kernel_generation(self):
        backend=update.MacProcesses();backend.policy=lambda path:object()
        class Operations:
            def __init__(self,policy):pass
            def listeners(self):return [321]
            def identity(self,pid):return (321,'start','exact expected argv','expected cwd')
        token=[0,0,0,0,0,321,0,99]
        with patch.object(update.life,'MacOperations',Operations),patch.object(update,'audit_token',return_value=token):
            self.assertEqual(backend.observe('/synthetic',healthy=False)['audit_token'],token)
    def test_generation_change_during_observation_refuses(self):
        backend=update.MacProcesses();backend.policy=lambda path:object()
        class Operations:
            def __init__(self,policy):pass
            def listeners(self):return [321]
            def identity(self,pid):return (321,'start','argv','cwd')
        with patch.object(update.life,'MacOperations',Operations),patch.object(update,'audit_token',side_effect=[[0]*8,[1]*8]):
            with self.assertRaisesRegex(UpdateError,'changed_during_inspection'):backend.observe('/synthetic',healthy=False)


class PythonClosureTests(unittest.TestCase):
    def test_importable_pyc_mutation_and_shadow_module_addition_refuse(self):
        fixture=Fixture();job=fixture.jobs[update.REMOTE];source=Path(job['working_directory'])/'controller'
        cached=write(source/'__pycache__/legacy_connector.cpython-312.pyc',b'synthetic cached code')
        snapshot=update.remote_closure(fixture.baseline);self.assertIn(str(cached),snapshot['files']);update.check_closure(snapshot)
        write(cached,b'changed executable bytecode')
        with self.assertRaisesRegex(UpdateError,'closure_changed'):update.check_closure(snapshot)
        write(cached,b'synthetic cached code');write(source/'ssl.py',b'# new import shadow')
        with self.assertRaisesRegex(UpdateError,'membership_changed'):update.check_closure(snapshot)

    def test_linked_importable_package_directory_refused(self):
        fixture=Fixture();source=Path(fixture.jobs[update.REMOTE]['working_directory'])/'controller'
        external=fixture.root/'linked-package';external.mkdir();write(external/'__init__.py',b'# importable target')
        (source/'linked').symlink_to(external,target_is_directory=True)
        with self.assertRaisesRegex(UpdateError,'directory_link'):update.remote_closure(fixture.baseline)

class LegacyDrainAdmissionTests(unittest.TestCase):
    def setUp(self):
        self.f=Fixture();self.state=self.f.root/'idle-state';self.state.mkdir(mode=0o700)
        database=self.state/'jobs.sqlite3';db=sqlite3.connect(database);db.execute('CREATE TABLE jobs(state TEXT)');db.commit();db.close();database.chmod(0o600)
        # This suite checks migration *from* the released daemon. The current
        # daemon changes independently and must never stand in for its predecessor.
        prior = Path(__file__).with_name('fixtures') / 'build27-supervised-server.py.txt'
        self.assertEqual(digest(prior.read_bytes()), '1e54bf354e1ec52da619d4f0c7e3a1680668699ad9aea5fbeb380fdf7c54d055')
        self.daemon = write(self.f.root / 'previous/controller/server/supervised_server.py', prior.read_bytes())
        self.policy=SimpleNamespace(data={'state':str(self.state),'port':9443},source_root=self.f.root/'previous')
        self.backend=update.MacProcesses();self.backend.policy=lambda _:self.policy
        self.expected={'identity':[321,'start','argv','cwd'],'audit_token':[0,0,0,0,0,321,0,12]}
    def test_unqualified_predecessor_refused_before_drain(self):
        self.daemon.write_bytes(self.daemon.read_bytes() + b'\n')
        with patch.object(update.life.MacOperations, 'run') as probe:
            with self.assertRaisesRegex(UpdateError, 'unqualified_graceful_shutdown_source'):
                self.backend.idle('/fixture', self.expected)
            probe.assert_not_called()

    def test_close_wait_http_request_refuses_idle_admission(self):
        with patch.object(update.life.MacOperations,'run',return_value='p321\nf4\nTST=LISTEN\nf5\nTST=CLOSE_WAIT'):
            with self.assertRaisesRegex(UpdateError,'active_http_request_blocks_update'):self.backend.idle('/fixture',self.expected)
    def test_retained_upload_temporary_refuses_without_cleanup(self):
        incoming=self.state/'.incoming-synthetic';incoming.write_bytes(b'preserved partial upload')
        with patch.object(update.life.MacOperations,'run',return_value='p321\nf4\nTST=LISTEN'):
            with self.assertRaisesRegex(UpdateError,'upload_staging_blocks_update'):self.backend.idle('/fixture',self.expected)
        self.assertEqual(incoming.read_bytes(),b'preserved partial upload')
    def test_failed_pause_admission_resumes_same_generation_before_service_changes(self):
        events=[];self.backend.observe=lambda *args,**kw:self.expected
        self.backend.idle=lambda *args:(_ for _ in ()).throw(UpdateError('active_http_request_blocks_update'))
        with patch.object(update,'signal_token',side_effect=lambda token,number:events.append((token,number))),patch.object(update,'audit_token',return_value=self.expected['audit_token']),patch.object(update.life.MacOperations,'run',return_value='T'):
            with self.assertRaisesRegex(UpdateError,'active_http_request_blocks_update'):
                self.backend.stop_server('/fixture',self.expected,before_shutdown=lambda:events.append('service changed'))
        self.assertEqual([event[1] for event in events],[__import__('signal').SIGSTOP,__import__('signal').SIGCONT])
        self.assertTrue(all(event[0]==self.expected['audit_token'] for event in events))

class LedgerAdmissionTests(unittest.TestCase):
    def setUp(self):
        self.f=Fixture();self.state=self.f.root/'ledger-state';self.state.mkdir(mode=0o700)
        self.path=self.state/'jobs.sqlite3';db=sqlite3.connect(self.path);db.execute('CREATE TABLE jobs(id TEXT,state TEXT)')
        db.execute("INSERT INTO jobs VALUES('retained-history','uncertain')");db.commit();db.close();self.path.chmod(0o600)
        self.policy=SimpleNamespace(data={'state':str(self.state)})
    def test_pending_job_refused_without_changing_rows(self):
        db=sqlite3.connect(self.path);db.execute("INSERT INTO jobs VALUES('active','running')");db.commit();db.close()
        with self.assertRaisesRegex(UpdateError,'pending_work_blocks_update'):
            with update.quiescent_ledger(self.policy,lock=True):pass
        db=sqlite3.connect(self.path);self.assertEqual(db.execute('SELECT COUNT(*) FROM jobs').fetchone()[0],2);db.close()
    def test_all_ledgers_checked_for_unacknowledged_lan_print(self):
        path=self.state/'lan-prints.sqlite3';db=sqlite3.connect(path);db.execute('CREATE TABLE lan_print_jobs(state TEXT,acknowledged INT)')
        db.execute("INSERT INTO lan_print_jobs VALUES('uncertain',0)");db.commit();db.close();path.chmod(0o600)
        with self.assertRaisesRegex(UpdateError,'unresolved_operation_blocks_update'):
            with update.quiescent_ledger(self.policy):pass
    def test_cleanup_writer_succeeds_after_admission_lock_is_released(self):
        writer=sqlite3.connect(self.path,timeout=0)
        with update.quiescent_ledger(self.policy,lock=True):
            with self.assertRaises(sqlite3.OperationalError):writer.execute("INSERT INTO jobs VALUES('cleanup','completed')")
        writer.rollback();writer.execute("INSERT INTO jobs VALUES('cleanup','completed')");writer.commit()
        self.assertEqual(writer.execute('SELECT COUNT(*) FROM jobs').fetchone()[0],2);writer.close()
    def test_inflight_uncommitted_writer_blocks_update_without_interrupt(self):
        writer=sqlite3.connect(self.path,timeout=0);writer.execute('BEGIN IMMEDIATE')
        with self.assertRaises(sqlite3.OperationalError):
            with update.quiescent_ledger(self.policy,lock=True):pass
        writer.execute("INSERT INTO jobs VALUES('finished','completed')");writer.commit();writer.close()

if __name__=='__main__':unittest.main()
