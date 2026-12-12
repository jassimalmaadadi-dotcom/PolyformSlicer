"""Explicit Companion update transaction. `inspect` is read-only; `apply` requires
its exact plan digest. No downloads, project rewrites, data migrations or cleanup.
Crash recovery restores BOTH verified previous service definitions before retry.

Runtime manifests are prepared by the release process, inside a signed .app:
 {schema_version:1, team_id, components:{LABEL:{root, app, files:{relative:sha256},
 identity:{...companion-build.json...}}}}
Installation input names the two owned label/plist pairs and their current release
manifest, data_schema, plus fixed read-only health probes. All paths are absolute.
"""
import argparse
import contextlib
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import re
import ssl
import stat
import subprocess
import time
import uuid
from .companion_identity import identity

LABEL_SETS = ({'com.polyform.studio.controller', 'com.polyform.studio.remote'},
              {'org.polyform.Studio.Companion.native', 'org.polyform.Studio.Companion.remote'})
class UpdateError(ValueError): pass

def digest(raw): return hashlib.sha256(raw).hexdigest()
def load_json(raw):
    def pairs(rows):
        value={}
        for key,item in rows:
            require(key not in value,'duplicate_json_key');value[key]=item
        return value
    value=json.loads(raw,object_pairs_hook=pairs,parse_constant=lambda value: (_ for _ in ()).throw(UpdateError('nonfinite_json')))
    require(type(value) is dict,'object_required');return value

def canonical(value): return json.dumps(value, sort_keys=True, separators=(',', ':')).encode()
def require(test, code):
    if not test: raise UpdateError(code)

def read(path, private=False, maximum=4*1024*1024):
    path = Path(path)
    require(path.is_absolute() and path.resolve() == path, 'unsafe_path')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1 and info.st_size <= maximum, 'unsafe_file')
        if private: require(stat.S_IMODE(info.st_mode) == 0o600, 'private_file_required')
        return stream.read(maximum + 1)

def hash_file(path, maximum=1024**3):
    path=Path(path);require(path.is_absolute() and path.resolve()==path,'unsafe_path')
    descriptor=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(descriptor,'rb') as source:
        info=os.fstat(source.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid==os.geteuid() and info.st_nlink==1 and info.st_size<=maximum,'unsafe_file')
        value=hashlib.sha256()
        while chunk:=source.read(1024*1024):value.update(chunk)
        after=os.fstat(source.fileno())
        require((after.st_ino,after.st_size,after.st_mtime_ns)==(info.st_ino,info.st_size,info.st_mtime_ns),'payload_changed')
        return value.hexdigest()

def atomic(path, raw):
    path = Path(path); temporary = path.with_name('.' + path.name + '.' + uuid.uuid4().hex)
    fd = os.open(temporary, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, 'wb') as stream: stream.write(raw); stream.flush(); os.fsync(stream.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try: os.fsync(directory)
        finally: os.close(directory)
    finally:
        if temporary.exists(): temporary.unlink() # only this unpublished temp file

def verify_signature(app, team):
    require(re.fullmatch(r'[A-Z0-9]{10}', team) is not None, 'invalid_team')
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', '-R',
                    '=anchor apple generic and certificate leaf[subject.OU] = "' + team + '"', str(app)],
                   check=True, timeout=30, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# A release lists every file of both signed apps with its seal. The owner's
# install has about 23,000 of them (the host carries a whole Python), which is
# 4.9 MB of JSON: over the 4 MB default that suits every other record.
RELEASE_MANIFEST_LIMIT = 64*1024*1024
# A transaction record carries the same listing (and the plists before and
# after), so on that install it is 8 to 10 MB. With the 4 MB default the tool
# could write its own record but never read it back: no second update, and no
# recover or rollback, would have run.
TRANSACTION_LIMIT = RELEASE_MANIFEST_LIMIT

def release(path, signature=verify_signature):
    raw = read(path, maximum=RELEASE_MANIFEST_LIMIT); value = load_json(raw)
    require(value.get('schema_version') == 1 and set(value) == {'schema_version','team_id','components'}, 'invalid_release')
    require(set(value['components']) in LABEL_SETS, 'invalid_labels')
    for label, component in value['components'].items():
        require(set(component) == {'root','app','files','identity'}, 'invalid_component')
        root, app = Path(component['root']), Path(component['app'])
        require(root.is_absolute() and root.resolve() == root and root.is_dir() and app.is_relative_to(root), 'invalid_runtime')
        require(app.is_dir() and app.resolve() == app and app.suffix == '.app', 'signed_app_required')
        require(component['files'] and isinstance(component['files'],dict), 'empty_payload')
        for name, seal in component['files'].items():
            local = Path(name)
            require(not local.is_absolute() and '..' not in local.parts and local.parts, 'payload_escape')
            require((root/local).is_relative_to(app), 'unsigned_payload')
            require(re.fullmatch(r'[0-9a-f]{64}',seal) is not None and hash_file(root/local) == seal, 'payload_changed')
        # Identity bytes must themselves be included in the signed app payload.
        ids = [root/name for name in component['files'] if name.endswith('/companion-build.json')]
        require(len(ids) == 1 and ids[0].is_relative_to(app), 'identity_unsealed')
        require(identity(ids[0]) == component['identity'] and component['identity']['version'] != 'development', 'identity_mismatch')
        signature(app, value['team_id'])
    return value, digest(raw)

class Updater:
    def __init__(self, installation, state, services, *, signature=verify_signature, fault=lambda phase: None):
        self.config = load_json(read(installation, private=True)); self.installation = str(installation)
        require(set(self.config) == {'current_release','plists','data_schema','health'}, 'invalid_installation')
        require(set(self.config['plists']) in LABEL_SETS, 'invalid_labels')
        require(type(self.config['data_schema']) is int and self.config['data_schema'] > 0, 'invalid_data_schema')
        self.state = Path(state)
        require(self.state.is_absolute() and self.state.resolve() == self.state, 'unsafe_state')
        if not self.state.exists(): self.state.mkdir(mode=0o700, parents=False)
        info=self.state.stat(); require(info.st_uid==os.geteuid() and stat.S_IMODE(info.st_mode)==0o700, 'private_state_required')
        self.services, self.signature, self.fault = services, signature, fault

    @contextlib.contextmanager
    def lock(self):
        fd=os.open(self.state/'lock',os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
        try:
            fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB); yield
        finally: os.close(fd)

    def inspect(self, candidate):
        current_path = self.config['current_release']
        current_receipt = self.state/'current.json'
        if current_receipt.exists(): current_path=load_json(read(current_receipt,private=True))['release']
        old, old_hash = release(current_path, self.signature); new, new_hash = release(candidate, self.signature)
        require(old['team_id']==new['team_id'] and old['components'].keys()==new['components'].keys()==self.config['plists'].keys(), 'release_owner_mismatch')
        before, after = {}, {}
        native_manifests = set()
        for label, path in self.config['plists'].items():
            raw=read(path,private=True); before[label]=raw.hex(); plist=plistlib.loads(raw)
            require(plist.get('Label')==label and isinstance(plist.get('ProgramArguments'),list), 'foreign_service')
            oldc,newc=old['components'][label],new['components'][label]
            require(oldc['root'] != newc['root'],'separate_staged_runtime_required')
            schema=self.config['data_schema']; a,b=oldc['identity'],newc['identity']
            require(b['data_read_min']<=schema<=b['data_read_max'] and b['data_write']==schema and
                    a['data_read_min']<=b['data_write']<=a['data_read_max'], 'data_migration_or_rollback_incompatible')
            require(b['client_min']<=2<=b['client_max'] and b['remote_protocol']==3 and a['remote_protocol']==3, 'client_incompatible')
            args=plist['ProgramArguments']; require(args and Path(args[0]).is_relative_to(oldc['root']), 'foreign_executable')
            if 'controller.server.native_server' in args:
                require(args.count('--manifest')==1 and args.index('--manifest')+1<len(args),'native_manifest_required')
                native_manifests.add(args[args.index('--manifest')+1])
            def remap(value):
                if isinstance(value,str) and Path(value).is_absolute() and Path(value).is_relative_to(oldc['root']):
                    relative=Path(value).relative_to(oldc['root'])
                    # Mutable configuration/data cannot live in a replaceable runtime.
                    require(str(relative) in newc['files'] or (Path(newc['root'])/relative).is_dir(), 'unsealed_runtime_argument')
                    return str(Path(newc['root'])/relative)
                return value
            plist['ProgramArguments']=[remap(arg) for arg in args]
            if 'WorkingDirectory' in plist: plist['WorkingDirectory']=remap(plist['WorkingDirectory'])
            after[label]=plistlib.dumps(plist,sort_keys=True).hex()
        require(len(native_manifests)<=1,'native_manifest_mismatch')
        config_updates = self._native_configuration(next(iter(native_manifests)), old, new) if native_manifests else {}
        plan={'schema_version':1,'installation_sha256':digest(read(self.installation,private=True)),
              'previous_release':str(current_path),'previous_sha256':old_hash,'candidate':str(candidate),'candidate_sha256':new_hash,
              'before':before,'after':after,'plists':self.config['plists'],'config_updates':config_updates,
              'previous_builds':{k:v['identity']['build_id'] for k,v in old['components'].items()},
              'candidate_builds':{k:v['identity']['build_id'] for k,v in new['components'].items()}}
        return plan,digest(canonical(plan))

    def _native_configuration(self, path, old, new):
        # Rebind executable identities without changing printer/controller
        # credentials, endpoints, state roots, ledgers or paired routes.
        from .fresh_install import camera_h264_qualified
        path=Path(path); raw=read(path,private=True); manifest=load_json(raw)
        require(manifest.get('kind')=='studio_native_lan_installation' and path.name=='installation.json' and path.parent.name=='private','native_manifest_required')
        old_apps={c['app'] for c in old['components'].values()};new_apps={c['app'] for c in new['components'].values()}
        require(len(old_apps)==len(new_apps)==1 and manifest['app'] in old_apps,'native_runtime_mismatch')
        for source,seal in manifest['files'].items():
            require(digest(read(source,private=seal['private']))==seal['sha256'],'installation_file_changed')
        old_app=Path(manifest['app']);new_app=Path(next(iter(new_apps)))
        runtime_manifest=new_app/'Contents/Resources/FreshRuntime/manifest.json'
        runtime_hash=digest(read(runtime_manifest));component=next(iter(new['components'].values()))
        require(str(runtime_manifest.relative_to(component['root'])) in component['files'],'runtime_manifest_unsealed')
        worker_path=Path(manifest['worker_config']);worker_raw=read(worker_path,private=True);worker=load_json(worker_raw)
        old_helper=Path(worker['lan_print']['executable'])
        require(old_helper.is_relative_to(old_app),'native_helper_mismatch')
        helper=new_app/old_helper.relative_to(old_app);helper_relative=str(helper.relative_to(component['root']))
        require(helper_relative in component['files'],'native_helper_unsealed')
        helper_hash=component['files'][helper_relative]
        require(manifest['files'][str(worker_path)]['sha256']==digest(worker_raw),'worker_configuration_changed')
        worker['lan_print']={**worker['lan_print'],'executable':str(helper),'executable_sha256':helper_hash,'root':str(new_app)}
        worker.pop('camera_h264_qualified_sha256',None)
        if camera_h264_qualified(new_app,runtime_hash):worker['camera_h264_qualified_sha256']=helper_hash
        worker_after=canonical(worker)
        manifest['app']=str(new_app);manifest['runtime_sha256']=runtime_hash
        require(manifest['files'].pop(str(old_helper),None) is not None,'native_helper_mismatch')
        manifest['files'][str(helper)]={'sha256':helper_hash,'private':False}
        manifest['files'][str(worker_path)]={'sha256':digest(worker_after),'private':True}
        after=canonical(manifest)
        updates={str(worker_path):{'before':worker_raw.hex(),'after':worker_after.hex()},str(path):{'before':raw.hex(),'after':after.hex()}}
        intent_path=path.parent/'setup-intent.json';intent_raw=read(intent_path,private=True);intent=load_json(intent_raw)
        require(intent['app']==str(old_app),'native_intent_changed')
        intent.update(app=str(new_app),runtime_sha256=runtime_hash)
        updates[str(intent_path)]={'before':intent_raw.hex(),'after':canonical(intent).hex()}
        context_path=path.parent/'Studio Companion Setup.json';context_raw=read(context_path,private=True);context=load_json(context_raw)
        require(context['manifest']['path']==str(path) and context['worker']['path']==str(worker_path),'native_context_changed')
        context['manifest']['sha256']=digest(after);context['worker']['sha256']=digest(worker_after)
        context['helper']={'path':str(helper),'sha256':helper_hash}
        updates[str(context_path)]={'before':context_raw.hex(),'after':canonical(context).hex()}
        return updates

    def _journal(self, value, phase):
        value['phase']=phase; atomic(self.state/'transaction.json',canonical(value)); self.fault(phase)

    def _restore(self, journal):
        # A corrupted/changed previous runtime is not a usable rollback.
        previous, seal=release(journal['previous_release'],self.signature)
        require(journal['plists']==self.config['plists'] and set(journal['before'])==set(self.config['plists']),'transaction_owner_mismatch')
        for label,encoded in journal['before'].items():
            definition=plistlib.loads(bytes.fromhex(encoded));component=previous['components'][label]
            executable=Path(definition['ProgramArguments'][0])
            require(definition['Label']==label and executable.is_relative_to(component['root']) and str(executable.relative_to(component['root'])) in component['files'],'rollback_service_invalid')
        require(seal==journal['previous_sha256'],'rollback_payload_changed')
        for label,path in journal['plists'].items():
            current=read(path,private=True).hex()
            require(current in (journal['before'][label],journal['after'][label]),'foreign_plist_changed')
        for path,change in journal['config_updates'].items():
            require(read(path,private=True).hex() in (change['before'],change['after']),'foreign_configuration_changed')
        self._journal(journal,'rolling_back')
        for label in journal['plists']: self.services.stop(label)
        for path,change in journal['config_updates'].items():atomic(path,bytes.fromhex(change['before']))
        for label,path in journal['plists'].items(): atomic(path,bytes.fromhex(journal['before'][label]))
        for label,path in journal['plists'].items(): self.services.start(label,path)
        require(self.services.healthy(journal['previous_builds'],self.config['health']), 'rollback_health_failed')
        atomic(self.state/'current.json',canonical({'release':journal['previous_release']}))
        self._journal(journal,'rolled_back')

    def recover(self):
        with self.lock():
            path=self.state/'transaction.json'
            if not path.exists(): return 'no_transaction'
            journal=load_json(read(path,private=True,maximum=TRANSACTION_LIMIT))
            if journal['phase'] in ('committed','rolled_back'): return journal['phase']
            self._restore(journal); return 'rolled_back'

    def apply(self, candidate, expected_plan):
        with self.lock():
            if (self.state/'transaction.json').exists():
                old=load_json(read(self.state/'transaction.json',private=True,maximum=TRANSACTION_LIMIT))
                require(old['phase'] in ('committed','rolled_back'),'recovery_required')
                atomic(self.state/('history-'+uuid.uuid4().hex+'.json'),canonical(old))
            plan,seal=self.inspect(candidate); require(seal==expected_plan,'plan_changed')
            self._journal(plan,'prepared')
            try:
                # Inspect again immediately before mutating services; signatures,
                # full file seals and live plists must still match review.
                require(self.inspect(candidate)[1]==seal,'plan_changed')
                self._journal(plan,'stopping')
                for label in plan['plists']: self.services.stop(label)
                for path,change in plan['config_updates'].items():atomic(path,bytes.fromhex(change['after']))
                for label,path in plan['plists'].items(): atomic(path,bytes.fromhex(plan['after'][label]))
                self._journal(plan,'switched')
                for label,path in plan['plists'].items(): self.services.start(label,path)
                self._journal(plan,'health_check')
                require(self.services.healthy(plan['candidate_builds'],self.config['health']), 'candidate_health_failed')
                atomic(self.state/'current.json',canonical({'release':str(candidate)}))
                self._journal(plan,'committed')
                return 'committed'
            except Exception:
                self._restore(plan)
                raise UpdateError('update_failed_previous_restored') from None

    def rollback(self):
        with self.lock():
            journal=load_json(read(self.state/'transaction.json',private=True,maximum=TRANSACTION_LIMIT))
            require(journal['phase']=='committed','no_committed_update')
            self._restore(journal)
            return 'rolled_back'

class LaunchAgentServices:
    def __init__(self, uid=None): self.domain='gui/'+str(os.geteuid() if uid is None else uid)
    def stop(self,label):
        require(any(label in labels for labels in LABEL_SETS),'invalid_label')
        result=subprocess.run(['/bin/launchctl','bootout',self.domain+'/'+label],capture_output=True,timeout=15)
        # launchctl error 3 means already absent (idempotent crash recovery).
        require(result.returncode in (0,3),'service_stop_failed')
    def start(self,label,path):
        # bootout returns before launchd has finished removing a running
        # service. A bootstrap inside that window fails with 37 (operation
        # already in progress): on 11 Nov 2026 that was 16 ms and it sent a
        # healthy update back. Wait for the old registration to go.
        deadline=time.monotonic()+30
        while subprocess.run(['/bin/launchctl','print',self.domain+'/'+label],capture_output=True,timeout=5).returncode==0:
            require(time.monotonic()<deadline,'previous_service_still_registered')
            time.sleep(0.1)
        subprocess.run(['/bin/launchctl','bootstrap',self.domain,str(path)],check=True,timeout=15,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    def healthy(self, builds, probes):
        deadline=time.monotonic()+30
        while time.monotonic()<deadline:
            try:
                if all(self.probe(label,build,probes[label]) for label,build in builds.items()): return True
            except (OSError,ValueError,KeyError,subprocess.SubprocessError): pass
            time.sleep(1)
        return False
    def probe(self,label,build,probe):
        status=subprocess.run(['/bin/launchctl','print',self.domain+'/'+label],capture_output=True,text=True,timeout=5)
        if status.returncode or 'state = running' not in status.stdout: return False
        pid=re.search(r'(?m)^\s*pid = ([0-9]+)\s*$',status.stdout)
        if not pid: return False
        if probe['kind']=='connector_file':
            value=load_json(read(probe['path'],private=True,maximum=8192))
            return value.get('build_id')==build and value.get('ready') is True and value.get('pid')==int(pid[1]) and 0<=time.time()-value['updated']<=45
        require(probe['kind']=='controller_https','invalid_health_probe')
        conf=load_json(read(probe['config'],private=True,maximum=8192))
        context=ssl.create_default_context(cafile=probe['certificate']); context.minimum_version=ssl.TLSVersion.TLSv1_2
        if hasattr(ssl,'VERIFY_X509_PARTIAL_CHAIN'): context.verify_flags|=ssl.VERIFY_X509_PARTIAL_CHAIN
        conn=http.client.HTTPSConnection(probe['host'],probe['port'],timeout=5,context=context)
        try:
            conn.connect()
            require(digest(conn.sock.getpeercert(binary_form=True))==probe['certificate_sha256'],'foreign_health_endpoint')
            conn.request('GET','/v1/health',headers={'Authorization':'Bearer '+conf['bearer_token']})
            response=conn.getresponse(); raw=response.read(16385)
            if response.status!=200 or len(raw)>16384:return False
            value=load_json(raw)
            return value.get('controller_id')==conf['controller_id'] and value.get('ok') is True and value.get('companion_build',{}).get('build_id')==build
        finally: conn.close()

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=('inspect','apply','recover','rollback'))
    parser.add_argument('--installation',type=Path,required=True);parser.add_argument('--state',type=Path,required=True)
    parser.add_argument('--candidate',type=Path);parser.add_argument('--expected-plan')
    args=parser.parse_args()
    try:
        manager=Updater(args.installation,args.state,LaunchAgentServices())
        if args.action=='inspect':
            require(args.candidate is not None,'candidate_required');plan,seal=manager.inspect(args.candidate)
            print(json.dumps({'plan_sha256':seal,'previous_builds':plan['previous_builds'],'candidate_builds':plan['candidate_builds'],'service_changes':False}))
        elif args.action=='apply':
            require(args.candidate is not None and args.expected_plan is not None,'reviewed_plan_required')
            print(json.dumps({'status':manager.apply(args.candidate,args.expected_plan)}))
        else: print(json.dumps({'status':getattr(manager,args.action)()}))
    except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError): raise SystemExit('companion_update_failed; inspect preserved transaction and run recover') from None
if __name__=='__main__':main()
