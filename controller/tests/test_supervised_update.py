import copy
import json
import os
from pathlib import Path
import plistlib
import subprocess
import select
import signal
import sqlite3
import time
import sys
import tempfile
import shutil
import unittest
from controller.companion_supervised_update import (SupervisedUpdater, candidate, CONTROLLER, REMOTE, audit_token, signal_token, remote_closure)
from controller.companion_update import UpdateError, canonical, digest


def write(path, data):
    path=Path(path);path.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
    path.write_bytes(data if isinstance(data,bytes) else canonical(data));path.chmod(0o600);return path

_OUTPUT_ROOT=None
def output_root():
    """Set STUDIO_SUPERVISED_TEST_OUTPUT to keep the files; otherwise a private temp folder is used and removed."""
    global _OUTPUT_ROOT
    if _OUTPUT_ROOT is None:
        configured=os.environ.get('STUDIO_SUPERVISED_TEST_OUTPUT')
        if configured: _OUTPUT_ROOT=Path(configured)
        else:
            import atexit,shutil
            _OUTPUT_ROOT=Path(tempfile.mkdtemp(prefix='studio-supervised-')).resolve()
            atexit.register(shutil.rmtree,_OUTPUT_ROOT,ignore_errors=True)
        _OUTPUT_ROOT.mkdir(parents=True,exist_ok=True)
    return _OUTPUT_ROOT


class Processes:
    """launchctl stop leaves supervised server alive, matching real guardian."""
    def __init__(self, fixture):
        self.f=fixture;self.running='old';self.events=[];self.fail_new=False;self.fail_old=False;self.generation=1
    def validate_candidate(self,path):pass
    def value(self, runtime):return {'identity':[100 if runtime=='old' else 200,'start-'+str(self.generation),runtime,'source'],
                                     'audit_token':[0,os.geteuid(),0,0,0,100 if runtime=='old' else 200,0,self.generation]}
    def observe(self,path,healthy=True):
        runtime='old' if str(path)==str(self.f.old_manifest) else 'new'
        if self.running is None:return None
        if self.running!=runtime:raise UpdateError('foreign_listener')
        return self.value(runtime)
    def idle(self,path,expected):return {"http_connections":0,"active_or_unacknowledged_operations":0}
    def resume_server(self,expected):pass
    def stop_server(self,path,expected,before_shutdown=lambda:None):
        current=self.observe(path,False)
        if current is None:return
        if current!=expected:raise UpdateError('foreign_or_restarted_controller')
        before_shutdown();self.events.append(('quiesce',self.running));self.running=None
    def stop(self,label):self.events.append(('stop',label))
    def start(self,label,path):
        self.events.append(('start',label))
        if label==CONTROLLER and self.running is None:
            args=plistlib.loads(Path(path).read_bytes())['ProgramArguments'];self.running='old' if args[2]==str(self.f.old_manifest) else 'new'
    def healthy(self,manifest,builds,connector):
        runtime='old' if str(manifest)==str(self.f.old_manifest) else 'new'
        if (runtime=='new' and self.fail_new) or (runtime=='old' and self.fail_old):raise UpdateError('health_failed')
        return self.observe(manifest)

class Fixture:
    def __init__(self):
        root=output_root()
        self.root=Path(tempfile.mkdtemp(prefix='case-',dir=root));self.packet=self.root/'packet';self.packet.mkdir(mode=0o700)
        self.old=self.root/'old';self.new=self.root/'candidate';self.old.mkdir();self.new.mkdir()
        self.old_app=self.old/'Controller.app';self.app=self.new/'Controller.app';self.remote_app=self.new/'Remote.app'
        self.old_manifest=self.old/'private/manifest.json';self.new_manifest=self.new/'private/manifest.json'
        self.old_worker=self.old/'private/worker.json';self.new_worker=self.new/'private/worker.json'
        old_exe=write(self.old_app/'Contents/MacOS/studio-ax-worker',b'old worker')
        old_runtime=self.old_app/'Contents/Resources/controller-runtime'
        old_python=write(old_runtime/'python/bin/python3.12',b'old interpreter');write(old_runtime/'python/lib/python3.12/stdlib.py',b'# old stdlib')
        old_source=old_runtime/'server-source';old_source.mkdir();write(old_source/'controller/legacy_connector.py',b'# old connector')
        self.old_data={'schema_version':4,'allow_start':True,'source_root':str(old_source),'interpreter':str(old_python),
              'worker_config':str(self.old_worker),'source_files':{},'files':{},'state':str(self.root/'preserved-state'),
              'config':str(self.old/'private/config.json'),'cert':str(self.old/'private/cert.pem'),'key':str(self.old/'private/key.pem'),
              'controller_id':'same-controller','actuation_policy':'paired_print_and_motion','startup_recovery':'quarantine_pending'}
        self.old_worker_data={'executable':str(old_exe),'executable_sha256':digest(old_exe.read_bytes()),'adapter':'connect',
                              'printer_id':'same-printer','expectedPrinterSerial':'SYNTHETIC123','stage_root':str(self.root/'preserved-stages')}
        write(self.old_worker,self.old_worker_data);write(self.old_manifest,self.old_data)
        self.components={};self.private=[]
        for label,app in [(CONTROLLER,self.app),(REMOTE,self.remote_app)]:
            runtime=app/'Contents/Resources/controller-runtime';python=write(runtime/'python/bin/python3.12',b'new interpreter')
            write(runtime/'python/lib/python3.12/stdlib.py',b'# new stdlib')
            exe=write(app/'Contents/MacOS/studio-ax-worker',b'new worker')
            identity={'build_id':('a' if label==CONTROLLER else 'b')*64,'version':'1.2.0','client_min':1,'client_max':2,'remote_protocol':3,
                      'data_read_min':1,'data_read_max':1,'data_write':1}
            source=runtime/'server-source/controller';write(source/'companion-build.json',identity);write(source/'service.py',b'# synthetic code')
            write(app/'Contents/Resources/controller-host.json',{'schema_version':1,'interpreter':str(python),
                  'interpreter_sha256':digest(python.read_bytes()),'manifest_path':str(self.new_manifest)})
            self.components[label]={'root':str(self.new),'app':str(app),'identity':identity,
                   'files':{str(p.relative_to(self.new)):digest(p.read_bytes()) for p in app.rglob('*') if p.is_file()}}
        runtime=self.app/'Contents/Resources/controller-runtime';exe=self.app/'Contents/MacOS/studio-ax-worker';python=runtime/'python/bin/python3.12'
        worker={**self.old_worker_data,'executable':str(exe),'executable_sha256':digest(exe.read_bytes())};write(self.new_worker,worker)
        self.new_data={**self.old_data,'source_root':str(runtime/'server-source'),'interpreter':str(python),'worker_config':str(self.new_worker),
              'files':{str(python):{'sha256':digest(python.read_bytes()),'private':False}},
              'source_files':{str(p):{'sha256':digest(p.read_bytes()),'private':False} for p in (runtime/'server-source').rglob('*') if p.is_file()}}
        write(self.new_manifest,self.new_data);self.private += [self.new_worker,self.new_manifest]
        remote_private=self.new/'private/remote';gateway=write(remote_private/'gateway.json',{'secret':'new-gateway','targets':['127.0.0.1:9443']})
        host=write(remote_private/'host.json',{'secret':'new-host'});endpoint=write(remote_private/'host.endpoint',b'wss://relay.invalid/studio/v3/host\n')
        self.private += [gateway,host,endpoint]
        self.private.append(write(remote_private/'edge-secrets-migration.json',{'APP_AUTH_V3':'Basic synthetic-app','HOST_AUTH_V3':'Basic synthetic-host','LEGACY_DISABLED':'false'}))
        self.jobs={};self.plists={}
        for label in (CONTROLLER,REMOTE):
            old_args=[str(old_exe),'--controller-host-manifest',str(self.old_manifest)] if label==CONTROLLER else [str(old_python),'-m','controller.remote_websocket_connector','--gateway-config',str(self.old/'gateway.json'),'--host-config',str(self.old/'host.json')]
            definition={'Label':label,'ProgramArguments':old_args,'WorkingDirectory':str(old_source),'RunAtLoad':True,'ProcessType':'Background'}
            live=write(self.root/'LaunchAgents'/(label+'.plist'),plistlib.dumps(definition));backup=write(self.packet/(label+'.plist'),live.read_bytes())
            self.jobs[label]={'plist':str(live),'rollback_plist':str(backup),'program_arguments':old_args,'working_directory':str(old_source),'plist_sha256':digest(live.read_bytes())}
            if label==CONTROLLER:definition['ProgramArguments']=[str(exe),'--controller-host-manifest',str(self.new_manifest)]
            else:
                rr=self.remote_app/'Contents/Resources/controller-runtime'
                definition['ProgramArguments']=[str(rr/'python/bin/python3.12'),'-m','controller.remote_websocket_connector','--gateway-config',str(gateway),'--host-config',str(host)]
                definition['WorkingDirectory']=str(rr/'server-source')
            staged=write(self.new/'private'/(label+'.plist'),plistlib.dumps(definition));self.plists[label]=str(staged);self.private.append(staged)
        self.baseline={'jobs':self.jobs};self.release=write(self.new/'release.json',{'schema_version':1,'team_id':'T'*10,'components':self.components})
        self.descriptor={'schema_version':1,'kind':'studio_supervised_update_candidate','release':str(self.release),
              'controller_manifest':str(self.new_manifest),'plists':self.plists,'private_files':{},'connector_health':str(remote_private/'connector-health.json'),
              'data_schema':1,'rollback_protocol':'legacy_and_v3_retained_until_owner_acceptance'}
        self.candidate=self.new/'candidate.json';self.reseal();self.processes=Processes(self)
    def reseal(self):
        self.descriptor['private_files']={str(p):digest(p.read_bytes()) for p in self.private};write(self.candidate,self.descriptor)
    def manager(self,**kw):
        return SupervisedUpdater(self.packet,'c'*64,self.root/'state',processes=self.processes,signature=lambda app,team:None,
               baseline_reader=lambda *args,**kwargs:copy.deepcopy(self.baseline),closure_reader=remote_closure,**kw)

class SupervisedUpdateTests(unittest.TestCase):
    def setUp(self):self.f=Fixture();self.u=self.f.manager()
    def inspect(self):return self.u.inspect(self.f.candidate)
    def assert_old(self):
        self.assertEqual(self.f.processes.running,'old')
        for job in self.f.jobs.values():self.assertEqual(Path(job['plist']).read_bytes(),Path(job['rollback_plist']).read_bytes())
    def test_inspect_never_stops_services_and_binds_generation(self):
        plan,_=self.inspect();self.assertEqual(self.f.processes.events,[]);self.assertEqual(plan['previous_server']['audit_token'][-1],1)
    def test_apply_quiesces_real_topology_before_switch_and_rolls_back(self):
        plan,seal=self.inspect();self.assertEqual(self.u.apply(self.f.candidate,seal),'committed');self.assertEqual(self.f.processes.running,'new')
        events=self.f.processes.events;self.assertLess(events.index(('stop',CONTROLLER)),events.index(('quiesce','old')))
        self.assertEqual(self.u.rollback(),'rolled_back');self.assert_old();self.assertIn(('quiesce','new'),events)
        self.assertEqual(json.loads(self.f.old_manifest.read_bytes()),self.f.old_data)
    def test_failed_candidate_health_restores_both_plists_and_old_server(self):
        _,seal=self.inspect();self.f.processes.fail_new=True
        with self.assertRaisesRegex(UpdateError,'previous_restored'):self.u.apply(self.f.candidate,seal)
        self.assert_old();self.assertEqual(self.u.recover(),'rolled_back')
    def test_a_failed_switch_records_what_stopped_it(self):
        _,seal=self.inspect();self.f.processes.fail_new=True
        with self.assertRaisesRegex(UpdateError,'previous_restored'):self.u.apply(self.f.candidate,seal)
        record=json.loads((self.u.state/'transaction.json').read_bytes())
        self.assertEqual(record['phase'],'rolled_back')
        self.assertEqual(record['failure'],{'during':'health_check','error':'UpdateError','code':'health_failed'})
    # The owner's install lists about 23,000 files; its record is 8 to 10 MB.
    def test_a_record_larger_than_the_default_read_limit_can_be_recovered_rolled_back_and_followed(self):
        _,seal=self.inspect();self.assertEqual(self.u.apply(self.f.candidate,seal),'committed')
        record=self.u.state/'transaction.json';plan=json.loads(record.read_bytes())
        plan['idle_evidence']={**plan.get('idle_evidence',{}),'listing':'x'*(5*1024*1024)};write(record,plan)
        self.assertGreater(record.stat().st_size,4*1024*1024)
        self.assertEqual(self.u.recover(),'committed')
        self.assertEqual(self.u.rollback(),'rolled_back');self.assert_old()
        _,seal=self.inspect();self.assertEqual(self.u.apply(self.f.candidate,seal),'committed','A later update archives the large record and proceeds')
        self.assertTrue(any(p.name.startswith('history-') for p in self.u.state.iterdir()))
    def test_rollback_health_failure_is_not_success(self):
        _,seal=self.inspect();self.u.apply(self.f.candidate,seal);self.f.processes.fail_old=True
        with self.assertRaisesRegex(UpdateError,'health_failed'):self.u.rollback()
        self.assertEqual(json.loads((self.u.state/'transaction.json').read_bytes())['phase'],'rollback_health_check')
    def test_changed_process_generation_invalidates_review_before_stop(self):
        _,seal=self.inspect();self.f.processes.generation+=1
        with self.assertRaisesRegex(UpdateError,'plan_changed'):self.u.apply(self.f.candidate,seal)
        self.assertEqual(self.f.processes.events,[])
    def test_changed_state_root_refused(self):
        body=dict(self.f.new_data);body['state']=str(self.f.root/'different-state');write(self.f.new_manifest,body);self.f.reseal()
        with self.assertRaisesRegex(UpdateError,'authority_or_state_changed'):self.inspect()
    def test_changed_printer_or_policy_refused(self):
        body=json.loads(self.f.new_worker.read_bytes());body['printer_id']='other';write(self.f.new_worker,body);self.f.reseal()
        with self.assertRaisesRegex(UpdateError,'policy_or_printer_changed'):self.inspect()
    def test_current_unsealed_private_change_refused(self):
        write(self.f.new_worker,b'{}')
        with self.assertRaisesRegex(UpdateError,'private_input_changed'):self.inspect()
    def test_legacy_retirement_before_acceptance_refused(self):
        self.f.descriptor['rollback_protocol']='legacy_disabled';self.f.reseal()
        with self.assertRaisesRegex(UpdateError,'external_rollback_not_preserved'):self.inspect()
    def test_rollback_refuses_foreign_live_plist_edits(self):
        _,seal=self.inspect();self.u.apply(self.f.candidate,seal);write(self.f.jobs[REMOTE]['plist'],b'foreign owner edit')
        with self.assertRaisesRegex(UpdateError,'foreign_plist_changed'):self.u.rollback()
        self.assertEqual(Path(self.f.jobs[REMOTE]['plist']).read_bytes(),b'foreign owner edit')
    def test_rollback_refuses_mutated_candidate_code(self):
        _,seal=self.inspect();self.u.apply(self.f.candidate,seal);write(self.f.app/'Contents/MacOS/studio-ax-worker',b'tampered')
        with self.assertRaisesRegex(UpdateError,'payload_changed'):self.u.rollback()
    def test_crash_after_quiescence_recovers_old_server(self):
        class Crash(BaseException):pass
        def crash(phase):
            if phase=='server_quiescent':raise Crash()
        self.u.fault=crash;_,seal=self.inspect()
        with self.assertRaises(Crash):self.u.apply(self.f.candidate,seal)
        self.assertIsNone(self.f.processes.running);self.u.fault=lambda phase:None
        self.assertEqual(self.u.recover(),'rolled_back');self.assert_old()
    def test_crash_after_first_candidate_start_recovers_without_recorded_new_pid(self):
        class Crash(BaseException):pass
        def crash(phase):
            if phase=='health_check':raise Crash()
        self.u.fault=crash;_,seal=self.inspect()
        with self.assertRaises(Crash):self.u.apply(self.f.candidate,seal)
        self.assertEqual(self.f.processes.running,'new');self.u.fault=lambda phase:None
        self.assertEqual(self.u.recover(),'rolled_back');self.assert_old()
    def test_second_cycle_rebaseline_binds_managed_build_and_rolls_back_to_it(self):
        _,seal=self.inspect();self.u.apply(self.f.candidate,seal)
        first_manifest=self.f.new_manifest;first_root=self.f.new;second=self.f.root/'candidate-second'
        shutil.copytree(first_root,second)
        def rebase(value):
            if isinstance(value,str):return value.replace(str(first_root),str(second))
            if isinstance(value,list):return [rebase(item) for item in value]
            if isinstance(value,dict):return {rebase(key):rebase(item) for key,item in value.items()}
            return value
        # A fresh baseline captures the exact just-installed version, including
        # both current plists; the original baseline/history remains untouched.
        packet=self.f.root/'second-baseline';packet.mkdir(mode=0o700);jobs={}
        for label,job in self.f.jobs.items():
            definition=plistlib.loads(Path(job['plist']).read_bytes());backup=write(packet/(label+'.plist'),Path(job['plist']).read_bytes())
            jobs[label]={**job,'rollback_plist':str(backup),'program_arguments':definition['ProgramArguments'],
                         'working_directory':definition['WorkingDirectory'],'plist_sha256':digest(backup.read_bytes())}
        for path in second.rglob('*.json'):
            write(path,rebase(json.loads(path.read_bytes())))
        for path in second.rglob('*.plist'):write(path,plistlib.dumps(rebase(plistlib.loads(path.read_bytes()))))
        release=json.loads((second/'release.json').read_bytes())
        for ordinal,(label,part) in enumerate(release['components'].items()):
            identity={**part['identity'],'version':'1.3.0','build_id':('d' if ordinal==0 else 'e')*64}
            for name in part['files']:
                if name.endswith('/companion-build.json'):write(second/name,identity)
            part['identity']=identity;part['files']={str(path.relative_to(second)):digest(path.read_bytes()) for path in Path(part['app']).rglob('*') if path.is_file()}
        write(second/'release.json',release)
        manifest_path=second/'private/manifest.json';manifest=json.loads(manifest_path.read_bytes())
        for path,item in manifest['source_files'].items():item['sha256']=digest(Path(path).read_bytes())
        write(manifest_path,manifest)
        descriptor=json.loads((second/'candidate.json').read_bytes())
        descriptor['private_files']={path:digest(Path(path).read_bytes()) for path in descriptor['private_files']};write(second/'candidate.json',descriptor)
        self.f.old_manifest=first_manifest;self.f.baseline={'jobs':jobs};self.f.processes.running='old'
        manager=SupervisedUpdater(packet,'f'*64,self.f.root/'state-second',processes=self.f.processes,signature=lambda app,team:None,
               baseline_reader=lambda *args,**kw:copy.deepcopy(self.f.baseline),closure_reader=remote_closure)
        plan,seal=manager.inspect(second/'candidate.json');self.assertEqual(plan['previous_builds'],{CONTROLLER:'a'*64,REMOTE:'b'*64})
        manager.apply(second/'candidate.json',seal);self.assertEqual(self.f.processes.running,'new')
        manager.rollback();self.assertEqual(self.f.processes.running,'old')
        for job in jobs.values():self.assertEqual(Path(job['plist']).read_bytes(),Path(job['rollback_plist']).read_bytes())
        self.assertTrue((self.u.state/'transaction.json').exists());self.assertEqual(json.loads((self.u.state/'transaction.json').read_bytes())['phase'],'committed')

    def test_final_forward_pause_admission_refusal_keeps_services_unchanged(self):
        _,seal=self.inspect()
        self.f.processes.stop_server=lambda *args,**kwargs:(_ for _ in ()).throw(UpdateError('active_http_request_blocks_update'))
        with self.assertRaisesRegex(UpdateError,'active_http_request_blocks_update'):self.u.apply(self.f.candidate,seal)
        self.assertEqual(self.f.processes.events,[]);self.assert_old()
        self.assertEqual(self.u.recover(),'refused_before_switch')
    def test_explicit_rollback_with_new_active_work_keeps_candidate_services(self):
        _,seal=self.inspect();self.u.apply(self.f.candidate,seal);self.f.processes.events=[]
        original=self.f.processes.observe
        def busy(path,healthy=True):
            if str(path)==str(self.f.new_manifest):raise UpdateError('pending_work_blocks_update')
            return original(path,healthy)
        self.f.processes.observe=busy
        with self.assertRaises(UpdateError):self.u.rollback()
        self.assertEqual(self.f.processes.events,[]);self.assertEqual(self.f.processes.running,'new')
        for label,path in self.f.plists.items():self.assertEqual(Path(self.f.jobs[label]['plist']).read_bytes(),Path(path).read_bytes())

    def test_recover_wrong_baseline_refuses_before_any_resume_or_service_change(self):
        plan,_=self.inspect();plan['phase']='quiescing_server';write(self.u.state/'transaction.json',plan)
        events=[];self.f.processes.resume_server=lambda expected:events.append('resumed')
        wrong=SupervisedUpdater(self.f.packet,'0'*64,self.u.state,processes=self.f.processes,signature=lambda app,team:None,
             baseline_reader=lambda *args,**kw:self.f.baseline,closure_reader=remote_closure)
        with self.assertRaisesRegex(UpdateError,'transaction_owner_mismatch'):wrong.recover()
        self.assertEqual(events,[]);self.assertEqual(self.f.processes.events,[])

    def test_recovery_old_server_fallback_handles_actual_lifecycle_exception(self):
        from controller import lifecycle as life
        plan,_=self.inspect();plan['phase']='stopping_services';write(self.u.state/'transaction.json',plan)
        original=self.f.processes.observe
        def production_identity(path,healthy=True):
            if str(path)==str(self.f.new_manifest):raise life.LifecycleError('foreign_listener')
            return original(path,healthy)
        self.f.processes.observe=production_identity
        self.assertEqual(self.u.recover(),'rolled_back');self.assert_old()
    def test_recovery_does_not_swallow_lifecycle_integrity_failure(self):
        from controller import lifecycle as life
        plan,_=self.inspect();plan['phase']='stopping_services';write(self.u.state/'transaction.json',plan)
        self.f.processes.observe=lambda *args,**kw:(_ for _ in ()).throw(life.LifecycleError('sealed_file_changed'))
        with self.assertRaisesRegex(life.LifecycleError,'sealed_file_changed'):self.u.recover()
        self.assertEqual(self.f.processes.events,[])
    def test_crash_after_old_server_restart_readopts_new_old_generation(self):
        class Crash(BaseException):pass
        _,seal=self.inspect();self.u.apply(self.f.candidate,seal)
        original_health=self.f.processes.healthy
        def crash_after_old_restart(manifest,builds,connector):
            if str(manifest)==str(self.f.old_manifest):
                self.f.processes.generation+=1;raise Crash()
            return original_health(manifest,builds,connector)
        self.f.processes.healthy=crash_after_old_restart
        with self.assertRaises(Crash):self.u.rollback()
        self.assertEqual(self.f.processes.running,'old');self.assertEqual(self.f.processes.generation,2)
        self.assertEqual(json.loads((self.u.state/'transaction.json').read_bytes())['phase'],'rollback_health_check')
        self.f.processes.healthy=original_health
        self.assertEqual(self.u.recover(),'rolled_back');self.assert_old()

    def test_alternate_signed_remote_root_refused_before_rebaseline_breakage(self):
        foreign=self.f.root/'foreign-remote';foreign.mkdir();shutil.copytree(self.f.remote_app,foreign/'Remote.app')
        release=json.loads(self.f.release.read_bytes());release['components'][REMOTE]['root']=str(foreign)
        release['components'][REMOTE]['app']=str(foreign/'Remote.app');write(self.f.release,release)
        with self.assertRaisesRegex(UpdateError,'single_supervised_stage_root_required'):self.inspect()
        self.assertEqual(self.f.processes.events,[])

    def test_failed_attempt_history_is_preserved(self):
        _,seal=self.inspect();self.f.processes.fail_new=True
        with self.assertRaises(UpdateError):self.u.apply(self.f.candidate,seal)
        self.f.processes.fail_new=False;_,seal=self.inspect();self.u.apply(self.f.candidate,seal)
        self.assertEqual(len(list(self.u.state.glob('history-*.json'))),1)

@unittest.skipUnless(sys.platform=='darwin','kernel audit tokens are macOS-only')
class AuditTokenOwnedChildTests(unittest.TestCase):
    def test_paused_sigint_drains_cleanup_writer_after_locks_release(self):
        from types import SimpleNamespace
        from controller.companion_supervised_update import quiescent_ledger
        root=Path(tempfile.mkdtemp(prefix='owned-drain-',dir=output_root()))
        database=root/'jobs.sqlite3';ready=root/'ready'
        db=sqlite3.connect(database);db.execute('CREATE TABLE jobs(id TEXT,state TEXT)');db.execute("INSERT INTO jobs VALUES('history','uncertain')");db.commit();db.close();database.chmod(0o600)
        script="""import sqlite3,sys,time
from pathlib import Path
Path(sys.argv[2]).write_text('ready')
try:
    time.sleep(30)
except KeyboardInterrupt:
    pass
finally:
    database=sqlite3.connect(sys.argv[1],timeout=0)
    database.execute("INSERT INTO jobs VALUES('cleanup','completed')")
    database.commit();database.close()
"""
        child=subprocess.Popen([sys.executable,'-I','-S','-B','-c',script,str(database),str(ready)])
        token=None
        try:
            deadline=time.monotonic()+5
            while not ready.exists() and time.monotonic()<deadline:time.sleep(0.01)
            self.assertTrue(ready.exists());token=audit_token(child.pid)
            signal_token(token,signal.SIGSTOP)
            while True:
                observed,status=os.waitpid(child.pid,os.WNOHANG|os.WUNTRACED)
                if observed:
                    self.assertEqual(observed,child.pid)
                    self.assertTrue(os.WIFSTOPPED(status))
                    self.assertEqual(os.WSTOPSIG(status),signal.SIGSTOP)
                    break
                self.assertLess(time.monotonic(),deadline);time.sleep(0.01)
            with quiescent_ledger(SimpleNamespace(data={'state':str(root)}),lock=True):signal_token(token,signal.SIGINT)
            signal_token(token,signal.SIGCONT)
            self.assertEqual(child.wait(timeout=5),0)
            db=sqlite3.connect(database);self.assertEqual(db.execute('SELECT id,state FROM jobs ORDER BY id').fetchall(),[('cleanup','completed'),('history','uncertain')]);db.close()
        finally:
            if child.poll() is None:
                if token:signal_token(token,signal.SIGCONT)
                child.terminate();child.wait(timeout=5)

    def test_only_exact_owned_child_generation_is_signaled(self):
        program = "import time,sys\ntry: print('ready', flush=True); time.sleep(30)\nexcept KeyboardInterrupt: sys.exit(0)"
        child = subprocess.Popen([sys.executable, "-I", "-S", "-B", "-c", program], stdout=subprocess.PIPE)
        try:
            self.assertTrue(select.select([child.stdout], [], [], 5)[0], "child did not report readiness")
            self.assertEqual(child.stdout.readline(), b"ready\n")
            token=audit_token(child.pid);wrong=list(token);wrong[7]=(wrong[7]+1)%(2**32)
            try:signal_token(wrong)
            except UpdateError:pass
            self.assertIsNone(child.poll(),'different PID generation was signaled')
            signal_token(token);self.assertEqual(child.wait(timeout=5),0)
            signal_token(token,signal.SIGCONT) # An exited generation is harmless, never a reused PID.
        finally:
            if child.poll() is None:child.terminate();child.wait(timeout=5)
            child.stdout.close()

if __name__=='__main__':unittest.main()
