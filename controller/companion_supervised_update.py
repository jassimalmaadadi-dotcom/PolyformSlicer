"""Explicit, generation-bound migration of an attested schema-4 installation.

Does not weaken fresh-release verification or impersonate a legacy v3 build.
Inspect is read-only. Apply requires its exact plan SHA and restores both old
plists plus the old supervised server on failure. No data migration or cleanup.
"""
import argparse
import contextlib
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import sqlite3
import subprocess
import time
import uuid
from . import lifecycle as life
from . import companion_legacy_migration as legacy
from .companion_identity import identity as build_identity
from .companion_update import (UpdateError, canonical, digest, read, load_json, require,
                               atomic, release, verify_signature, hash_file, LaunchAgentServices, TRANSACTION_LIMIT)

CONTROLLER, REMOTE = legacy.LABELS

def audit_token(pid):
    """Kernel task audit token includes PID generation; never a PID-only handle."""
    lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
    port = ctypes.c_uint(); current = ctypes.c_uint.in_dll(lib, 'mach_task_self_').value
    require(lib.task_name_for_pid(current, pid, ctypes.byref(port)) == 0, 'process_token_unavailable')
    try:
        token = (ctypes.c_uint * 8)(); count = ctypes.c_uint(8)
        require(lib.task_info(port.value, 15, token, ctypes.byref(count)) == 0 and count.value == 8 and
                token[5] == pid and token[1] == os.geteuid(), 'process_token_unavailable')
        return list(token)
    finally: lib.mach_port_deallocate(current, port.value)

def signal_token(token, number=signal.SIGINT):
    require(type(token) is list and len(token) == 8 and all(type(x) is int and 0 <= x < 2**32 for x in token) and
            token[1] == os.geteuid() and token[5] > 1, 'invalid_process_token')
    require(number in (signal.SIGINT,signal.SIGSTOP,signal.SIGCONT),'invalid_transition_signal')
    lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
    operation = getattr(lib, 'proc_signal_with_audittoken', None)
    require(operation is not None, 'generation_bound_signal_unavailable')
    value = (ctypes.c_uint * 8)(*token)
    result = operation(ctypes.byref(value), number)
    require(result == 0 or ctypes.get_errno() == errno.ESRCH, 'server_quiescence_refused')


def baseline(packet, expected, *, live=False, runner=subprocess.run):
    packet = Path(packet); raw = read(packet/'baseline.json', private=True)
    require(digest(raw) == expected, 'baseline_review_changed'); value = load_json(raw)
    require(value.get('kind') == 'studio_legacy_runtime_attestation' and value.get('legacy_rollback_baseline_verified') is True and
            set(value['jobs']) == {CONTROLLER, REMOTE}, 'verified_legacy_baseline_required')
    if live: legacy.verify(packet, expected, runner=runner)
    else:
        # Live plists may now contain our journaled candidate. All original code,
        # credentials, policy and backup plists must still match the old seal.
        plists = {job['plist'] for job in value['jobs'].values()}
        for path, seal in value['files'].items():
            if path in plists: continue
            actual = legacy.file_seal(path)
            require(all(actual[key] == seal[key] for key in ('resolved','sha256','bytes','mode')), 'legacy_payload_changed')
        for item in value['signatures']:
            actual = legacy.signature(item['path'], runner)
            require(actual['verified'] and actual['identity'] == item['identity'], 'legacy_signature_changed')
        for job in value['jobs'].values():
            require(digest(read(job['rollback_plist'], private=True)) == job['plist_sha256'], 'rollback_plist_changed')
    return value


def previous_builds(previous):
    """Legacy peers have no fabricated release identity; later cycles bind it."""
    jobs=previous['jobs'];manifest=load_json(read(jobs[CONTROLLER]['program_arguments'][2],private=True))
    paths={CONTROLLER:Path(manifest['source_root'])/'controller/companion-build.json',
           REMOTE:Path(jobs[REMOTE]['working_directory'])/'controller/companion-build.json'}
    if not any(path.exists() for path in paths.values()):return None
    require(all(path.is_file() for path in paths.values()),'mixed_previous_release_identity')
    result={}
    for label,path in paths.items():
        value=build_identity(path)
        require(value['version']!='development' and value['remote_protocol']==3 and
                value['data_read_min']<=1<=value['data_read_max'] and value['data_write']==1,'previous_release_incompatible')
        result[label]=value['build_id']
    return result


def closure_inventory(roots, environment_files):
    result={str(path):legacy.file_seal(path) for path in environment_files}
    for root_name in roots:
        root=Path(root_name);require(root.is_dir() and root.resolve()==root,'legacy_python_closure_missing')
        for path in sorted(root.rglob('*')):
            # Only non-importable pkg-config build metadata is excluded. Cached
            # .pyc IS executable Python input even with bytecode writing disabled.
            if 'pkgconfig' in path.relative_to(root).parts:continue
            require(not path.is_symlink() or path.is_file(),'unsealed_python_directory_link')
            if path.is_file():result[str(path)]=legacy.file_seal(path)
    return result


def remote_closure(value):
    """Attest legacy external-runtime venv OR later signed standalone layout."""
    job=value['jobs'][REMOTE];python=Path(job['program_arguments'][0]);actual=python.resolve(strict=True)
    roots=sorted({str(Path(job['working_directory'])/'controller'),str(python.parent.parent/'lib'),str(actual.parent.parent/'lib')})
    extras=[str(actual)];environment=python.parent.parent/'pyvenv.cfg'
    if environment.is_file():extras.append(str(environment));layout='legacy_venv'
    else:
        app=next((parent for parent in python.parents if parent.suffix=='.app'),None)
        require(app is not None and python==app/'Contents/Resources/controller-runtime/python/bin/python3.12' and
                actual==python and (python.parent.parent/'lib/python3.12').is_dir(),'legacy_python_environment_missing')
        layout='signed_standalone'
    return {'schema_version':1,'layout':layout,'roots':roots,'environment_files':extras,'files':closure_inventory(roots,extras)}


def check_closure(expected):
    require(set(expected)=={'schema_version','layout','roots','environment_files','files'} and expected['schema_version']==1,'invalid_python_closure')
    actual=closure_inventory(expected['roots'],expected['environment_files'])
    require(actual.keys()==expected['files'].keys(),'legacy_python_closure_membership_changed')
    for path,seal in expected['files'].items():
        require(all(actual[path][key]==seal[key] for key in ('resolved','sha256','bytes','mode')),'legacy_python_closure_changed')


def candidate(path, previous, *, signature=verify_signature):
    raw = read(path, private=True); value = load_json(raw)
    require(set(value) - {'bridge_plugin_accepted'} == {'schema_version','kind','release','controller_manifest','plists','private_files','connector_health','data_schema','rollback_protocol'} and
            value['schema_version'] == 1 and value['kind'] == 'studio_supervised_update_candidate', 'invalid_supervised_candidate')
    # 'original_pairing_retained': the owner's transition. The candidate's
    # connector keeps the live pairing files byte for byte, so the relay and
    # the iPad are untouched and the old runtime remains a complete rollback.
    require(value['rollback_protocol'] in ('legacy_and_v3_retained_until_owner_acceptance','original_pairing_retained'), 'external_rollback_not_preserved')
    retained = value['rollback_protocol'] == 'original_pairing_retained'
    require(value['data_schema'] == 1 and set(value['plists']) == {CONTROLLER, REMOTE}, 'incompatible_supervised_candidate')
    bundle, bundle_hash = release(Path(value['release']), signature)
    require(set(bundle['components']) == {CONTROLLER, REMOTE}, 'supervised_labels_required')
    for component in bundle['components'].values():
        identity = component['identity']
        require(identity['remote_protocol'] == 3 and identity['client_min'] <= 2 <= identity['client_max'] and
                identity['data_read_min'] <= 1 <= identity['data_read_max'] and identity['data_write'] == 1, 'candidate_compatibility_mismatch')
    for item, expected in value['private_files'].items():
        require(digest(read(item, private=True)) == expected, 'candidate_private_input_changed')
    manifest_path = Path(value['controller_manifest']); require(str(manifest_path) in value['private_files'], 'candidate_manifest_unsealed')
    old_path = Path(previous['jobs'][CONTROLLER]['program_arguments'][2])
    old = load_json(read(old_path, private=True)); new = load_json(read(manifest_path, private=True))
    for table in ('files','source_files'):
        for file,seal in new[table].items():
            require(set(seal)=={'sha256','private'} and type(seal['private']) is bool and hash_file(file)==seal['sha256'],'candidate_policy_file_changed')
            if seal['private']:read(file,private=True)
    require(old['schema_version'] == new['schema_version'] == 4 and old['allow_start'] is True and new['allow_start'] is True, 'supervised_restart_policy_required')
    runtime_keys = {'source_root','interpreter','source_files','files','worker_config'}
    require({k:v for k,v in old.items() if k not in runtime_keys} == {k:v for k,v in new.items() if k not in runtime_keys}, 'supervised_authority_or_state_changed')
    old_worker = load_json(read(old['worker_config'], private=True)); new_worker = load_json(read(new['worker_config'], private=True))
    require(str(Path(new['worker_config'])) in value['private_files'], 'candidate_worker_unsealed')
    old_policy = {k:v for k,v in old_worker.items() if k not in {'executable','executable_sha256'}}
    new_policy = {k:v for k,v in new_worker.items() if k not in {'executable','executable_sha256'}}
    if 'bridge_plugin_accepted' in value:
        # The owner accepted one vendor update of the plugin the status bridge
        # loads. Only that fingerprint may differ, the file must still be the
        # reviewed bytes, and it must carry the named developer's signature.
        accepted = value['bridge_plugin_accepted']; old_bridge, new_bridge = old_policy.get('bambu_bridge'), new_policy.get('bambu_bridge')
        require(isinstance(accepted, dict) and set(accepted) == {'sha256','previous_sha256','team'} and
                all(type(item) is str for item in accepted.values()) and
                re.fullmatch(r'[0-9a-f]{64}', accepted['sha256']) is not None and accepted['sha256'] != accepted['previous_sha256'] and
                isinstance(old_bridge, dict) and isinstance(new_bridge, dict) and
                old_bridge.get('plugin_sha256') == accepted['previous_sha256'] and
                new_bridge.get('plugin_sha256') == accepted['sha256'], 'bridge_plugin_acceptance_mismatch')
        # The configured path may pass through a link to another disk; check
        # the bytes it leads to now. The bridge re-checks them at every start.
        try: plugin_file = Path(new_bridge['plugin']).resolve(strict=True)
        except OSError: raise UpdateError('bridge_plugin_changed_since_review') from None
        require(hash_file(plugin_file) == accepted['sha256'], 'bridge_plugin_changed_since_review')
        try: signature(plugin_file, accepted['team'])
        except (OSError, subprocess.SubprocessError): raise UpdateError('bridge_plugin_signature_invalid') from None
        new_policy = {**new_policy, 'bambu_bridge': {**new_bridge, 'plugin_sha256': accepted['previous_sha256']}}
    require(old_policy == new_policy, 'worker_policy_or_printer_changed')
    controller = bundle['components'][CONTROLLER]; remote = bundle['components'][REMOTE]
    app = Path(controller['app'])
    old_app=next(parent for parent in Path(previous['jobs'][CONTROLLER]['program_arguments'][0]).parents if parent.suffix=='.app')
    require(Path(controller['root']).is_relative_to(old_app.parent.parent) and not Path(controller['root']).is_relative_to(old_app.parent), 'separate_rebaselinable_runtime_required')
    require(Path(remote['root'])==Path(controller['root']),'single_supervised_stage_root_required')
    resources = app/'Contents/Resources'; bootstrap = load_json(read(resources/'controller-host.json'))
    require(bootstrap == {'schema_version':1,'interpreter':new['interpreter'],
                         'interpreter_sha256':new['files'][new['interpreter']]['sha256'],'manifest_path':str(manifest_path)}, 'signed_host_bootstrap_mismatch')
    require(Path(new['source_root']) == resources/'controller-runtime/server-source' and
            Path(new['interpreter']) == resources/'controller-runtime/python/bin/python3.12', 'signed_host_runtime_mismatch')
    require(new_worker['executable'] == str(app/'Contents/MacOS/studio-ax-worker') and
            new_worker['executable_sha256'] == controller['files'][str(Path(new_worker['executable']).relative_to(controller['root']))], 'signed_worker_mismatch')
    for key in ('source_root','interpreter'):
        require(Path(new[key]).is_relative_to(app), 'unsigned_controller_code')
    for path in new['source_files']:
        require(str(Path(path).relative_to(controller['root'])) in controller['files'], 'unsigned_controller_code')
    before, after = {}, {}
    for label, source in value['plists'].items():
        require(source in value['private_files'], 'candidate_plist_unsealed')
        raw_plist = read(source, private=True); plist = plistlib.loads(raw_plist); args = plist.get('ProgramArguments', [])
        component = bundle['components'][label]
        require(plist.get('Label') == label and args and Path(args[0]).is_relative_to(component['app']) and
                str(Path(args[0]).relative_to(component['root'])) in component['files'], 'candidate_executable_unsealed')
        original = previous['jobs'][label]; old_plist = plistlib.loads(read(original['rollback_plist'], private=True))
        mutable = {'ProgramArguments','WorkingDirectory'}
        require({k:v for k,v in old_plist.items() if k not in mutable} == {k:v for k,v in plist.items() if k not in mutable}, 'service_policy_changed')
        if label == CONTROLLER:
            require(args == [new_worker['executable'], '--controller-host-manifest', str(manifest_path)], 'supervised_service_shape_changed')
        else:
            require(len(args) == 7 and args[1:4] == ['-m','controller.remote_websocket_connector','--gateway-config'] and args[5] == '--host-config', 'remote_service_shape_changed')
            require(args[4] in value['private_files'] and args[6] in value['private_files'], 'remote_credentials_unsealed')
            endpoint = Path(args[6]).with_suffix('.endpoint')
            require(str(endpoint) in value['private_files'], 'remote_endpoint_unsealed')
            if retained:
                # Exactly the live pairing: same gateway, host and endpoint bytes
                # as the running connector, and still the original route.
                live = previous['jobs'][REMOTE]['program_arguments']
                for new_file, old_file in ((args[4], live[4]), (args[6], live[6]), (endpoint, Path(live[6]).with_suffix('.endpoint'))):
                    require(read(new_file, private=True) == read(old_file, private=True), 'retained_pairing_changed')
                require(read(endpoint, private=True).decode().strip().endswith('/studio/v1/host'), 'original_pairing_required')
                require(not (Path(args[6]).parent/'edge-secrets-migration.json').exists(), 'retained_pairing_carries_no_edge_input')
            else:
                require(read(endpoint, private=True).decode().strip().endswith('/studio/v3/host'), 'v3_remote_endpoint_required')
            require(Path(plist['WorkingDirectory']).is_relative_to(remote['app']) and
                    value['connector_health'] == str(Path(args[6]).parent/'connector-health.json'), 'remote_runtime_mismatch')
            if not retained:
                edge_path=Path(args[6]).parent/'edge-secrets-migration.json'
                require(str(edge_path) in value['private_files'] and load_json(read(edge_path,private=True)).get('LEGACY_DISABLED')=='false','migration_edge_rollback_required')
        before[label] = read(original['rollback_plist'], private=True).hex(); after[label] = raw_plist.hex()
    return value, bundle, digest(raw), bundle_hash, before, after


@contextlib.contextmanager
def quiescent_ledger(policy, *, lock=False):
    """No row changes. Locks are released BEFORE graceful shutdown resumes."""
    root=Path(policy.data['state']);paths=sorted(root.glob('*.sqlite3'))
    require(root/'jobs.sqlite3' in paths,'jobs_ledger_missing')
    databases=[]
    try:
        for path in paths:
            require(path.resolve()==path and path.is_file(),'unsafe_ledger')
            before=path.stat();require(before.st_uid==os.geteuid() and before.st_mode&0o777==0o600,'unsafe_ledger')
            database=sqlite3.connect(path.as_uri()+('?mode=rw' if lock else '?mode=ro'),uri=True,timeout=0,isolation_level=None)
            databases.append(database);database.execute('BEGIN IMMEDIATE' if lock else 'BEGIN')
            after=path.stat();require((before.st_dev,before.st_ino)==(after.st_dev,after.st_ino),'ledger_replaced')
            for (table,) in database.execute("SELECT name FROM sqlite_master WHERE type='table'"):
                quoted='"'+table.replace('"','""')+'"'
                columns={row[1] for row in database.execute('PRAGMA table_info('+quoted+')')}
                for field in ('state','status'):
                    if field not in columns:continue
                    active=('accepted','awaiting_execution','running','pending','queued','prepared','uploading','sending','sent','dispatching','executing','active','in_progress','receiving','staging','transferring','starting','stopping','waiting')
                    query='SELECT COUNT(*) FROM '+quoted+' WHERE "'+field+'" IN ('+','.join('?' for _ in active)+')'
                    require(database.execute(query,active).fetchone()[0]==0,'pending_work_blocks_update')
                    if 'acknowledged' in columns:
                        require(database.execute('SELECT COUNT(*) FROM '+quoted+' WHERE "'+field+'" IN (?,?,?) AND acknowledged=0',('uncertain','attention','unconfirmed')).fetchone()[0]==0,'unresolved_operation_blocks_update')
        yield
    finally:
        for database in reversed(databases):
            if database.in_transaction:database.rollback()
            database.close()


class MacProcesses:
    def __init__(self): self.services = LaunchAgentServices()
    def policy(self, path):
        policy = life.Policy(Path(path)); policy.configuration(); policy.admission(time.time())
        with quiescent_ledger(policy): pass
        return policy
    def validate_candidate(self,path):self.policy(path)
    def observe(self, path, *, healthy=True):
        policy = self.policy(path); operations = life.MacOperations(policy); listeners = operations.listeners()
        if not listeners:
            require(not operations.pending_server(), 'unbound_server_process_present'); return None
        require(len(listeners) == 1, 'multiple_controller_listeners')
        identity = list(operations.identity(listeners[0])); token = audit_token(listeners[0])
        if healthy: require(operations.healthy(policy.configuration()), 'controller_unhealthy')
        require(operations.listeners() == listeners and list(operations.identity(listeners[0])) == identity and audit_token(listeners[0]) == token, 'controller_changed_during_inspection')
        return {'identity':identity,'audit_token':token}
    def idle(self,path,expected):
        policy=self.policy(path);pid=expected['identity'][0]
        # This exact old/new server catches KeyboardInterrupt and executes its
        # cleanup finally. SIGTERM would skip that path and is never used.
        script=policy.source_root/'controller/server/supervised_server.py'
        require(digest(script.read_bytes()) in {'fe7557716350be97d35e14fbbcd97818e215bf31fde95786a33edd9448a260dd',
                '1e54bf354e1ec52da619d4f0c7e3a1680668699ad9aea5fbeb380fdf7c54d055'},'unqualified_graceful_shutdown_source')
        operations=life.MacOperations(policy)
        sockets=operations.run(['/usr/sbin/lsof','-nP','-a','-p',str(pid),'-iTCP:'+str(policy.data['port']),'-FT'],absence=True)
        states=[line[4:] for line in sockets.splitlines() if line.startswith('TST=')]
        require(states==['LISTEN'],'active_http_request_blocks_update')
        root=Path(policy.data['state'])
        require(not any(root.rglob('.incoming-*')),'upload_staging_blocks_update')
        with quiescent_ledger(policy):pass
        return {'http_connections':0,'active_or_unacknowledged_operations':0,'incoming_upload_files':0,'shutdown_source_sha256':digest(script.read_bytes())}
    def resume_server(self,expected):signal_token(expected['audit_token'],signal.SIGCONT)
    def stop_server(self, path, expected, before_shutdown=lambda:None):
        require(self.observe(path,healthy=False)==expected,'foreign_or_restarted_controller')
        paused=False
        try:
            signal_token(expected['audit_token'],signal.SIGSTOP);paused=True
            deadline=time.monotonic()+2
            while True:
                state=life.MacOperations.run(['/bin/ps','-p',str(expected['identity'][0]),'-o','stat='])
                if state.startswith('T'):break
                require(time.monotonic()<deadline,'server_pause_unconfirmed');time.sleep(0.01)
            require(audit_token(expected['identity'][0])==expected['audit_token'],'server_generation_changed')
            self.idle(path,expected)
            policy=self.policy(path)
            # A stopped in-flight writer holds its lock and causes refusal;
            # no daemon/helper is stopped until all admissions are proven idle.
            with quiescent_ledger(policy,lock=True):
                before_shutdown()
                signal_token(expected['audit_token'],signal.SIGINT)
            # Worker/report shutdown may journal. Release every SQLite write
            # lock before CONT so the installed finally block can complete.
            self.resume_server(expected);paused=False
            deadline=time.monotonic()+30
            while time.monotonic()<deadline:
                operations=life.MacOperations(policy)
                if not operations.listeners() and not operations.pending_server():return
                time.sleep(0.1)
            raise UpdateError('controller_did_not_drain')
        finally:
            if paused:self.resume_server(expected)
    def stop(self, label): self.services.stop(label)
    def start(self, label, path): self.services.start(label, path)
    def healthy(self, manifest, builds, connector_health):
        deadline = time.monotonic()+120
        while time.monotonic() < deadline:
            try:
                observed = self.observe(manifest)
                if observed is None: raise UpdateError('server_not_started')
                policy = self.policy(manifest); d = policy.data
                if builds is None:
                    # Legacy rollback is checked as legacy, without requiring or
                    # inventing v3 identity/heartbeat fields it never provided.
                    result = subprocess.run(['/bin/launchctl','print',self.services.domain+'/'+REMOTE],capture_output=True,text=True,timeout=5)
                    if result.returncode == 0 and 'state = running' in result.stdout: return observed
                else:
                    probes = {CONTROLLER:{'kind':'controller_https','config':d['config'],'host':d['tls_host'],'port':d['port'],
                                          'certificate':d['cert'],'certificate_sha256':d['certificate_pin']},
                              REMOTE:{'kind':'connector_file','path':connector_health}}
                    if all(self.services.probe(label, build, probes[label]) for label,build in builds.items()): return observed
            except (OSError,ValueError,subprocess.SubprocessError): pass
            time.sleep(1)
        raise UpdateError('supervised_health_failed')


class SupervisedUpdater:
    def __init__(self, packet, expected_baseline, state, *, processes=None, signature=verify_signature,
                 baseline_reader=baseline, closure_reader=remote_closure, fault=lambda phase:None):
        self.packet = Path(packet); self.baseline_sha = expected_baseline; self.state = Path(state)
        require(self.state.is_absolute() and self.state.resolve() == self.state, 'unsafe_state')
        if not self.state.exists(): self.state.mkdir(mode=0o700)
        require(self.state.stat().st_uid == os.geteuid() and self.state.stat().st_mode & 0o777 == 0o700, 'private_state_required')
        self.processes = processes or MacProcesses(); self.signature=signature; self.baseline_reader=baseline_reader; self.closure_reader=closure_reader; self.fault=fault
    @contextlib.contextmanager
    def lock(self):
        fd=os.open(self.state/'lock',os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
        try: fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB); yield
        finally: os.close(fd)
    def inspect(self, path):
        previous = self.baseline_reader(self.packet,self.baseline_sha,live=True)
        value,bundle,seal,release_seal,before,after = candidate(path,previous,signature=self.signature)
        self.processes.validate_candidate(value['controller_manifest'])
        old_manifest = previous['jobs'][CONTROLLER]['program_arguments'][2]
        observed = self.processes.observe(old_manifest); require(observed is not None, 'current_server_required')
        idle=self.processes.idle(old_manifest,observed)
        for label, old in before.items():
            require(read(previous['jobs'][label]['plist'],private=True).hex() == old, 'live_plist_changed')
        plan = {'schema_version':1,'kind':'supervised_cutover','baseline_sha256':self.baseline_sha,'packet':str(self.packet),
                'candidate':str(path),'candidate_sha256':seal,'release_sha256':release_seal,
                'previous_manifest':old_manifest,'candidate_manifest':value['controller_manifest'],
                'previous_server':observed,'idle_evidence':idle,'plists':{label:job['plist'] for label,job in previous['jobs'].items()},
                'before':before,'after':after,'legacy_python_closure':self.closure_reader(previous),
                'candidate_builds':{label:part['identity']['build_id'] for label,part in bundle['components'].items()},
                'previous_builds':previous_builds(previous),
                'previous_connector_health':str(Path(previous['jobs'][REMOTE]['program_arguments'][6]).parent/'connector-health.json'),
                'connector_health':value['connector_health'],'rollback_protocol':value['rollback_protocol'],
                'server_quiescence':'kernel generation-bound pause, zero HTTP/upload/jobs, queue SIGINT, release ledger locks, resume and await cleanup'}
        return plan,digest(canonical(plan))
    def journal(self, plan, phase):
        plan['phase']=phase; atomic(self.state/'transaction.json',canonical(plan)); self.fault(phase)
    def journal_owner(self,plan):
        require(plan['packet']==str(self.packet) and plan['baseline_sha256']==self.baseline_sha,'transaction_owner_mismatch')
        previous=self.baseline_reader(self.packet,self.baseline_sha,live=False)
        require(plan['plists']=={label:job['plist'] for label,job in previous['jobs'].items()},'transaction_owner_mismatch')
        return previous
    def restore(self, plan):
        previous=self.journal_owner(plan);check_closure(plan['legacy_python_closure'])
        _, _, candidate_seal, release_seal, _, _ = candidate(plan['candidate'],previous,signature=self.signature)
        require(candidate_seal==plan['candidate_sha256'] and release_seal==plan['release_sha256'],'candidate_changed_before_recovery')
        require(plan['plists']=={label:job['plist'] for label,job in previous['jobs'].items()},'transaction_owner_mismatch')
        for label,path in plan['plists'].items():
            require(read(path,private=True).hex() in (plan['before'][label],plan['after'][label]),'foreign_plist_changed')
        # Stop both guardians/carriers first, then quiesce only a server with
        # the recorded candidate identity. A crash before health may require
        # acquiring its exact policy-bound identity; foreign code is never killed.
        # Preflight active work before touching either service. A rollback is
        # not permission to cut a new upload or printer operation short.
        for known in ('previous_server','candidate_server','rollback_server'):
            if known in plan:self.processes.resume_server(plan[known])
        server=None;old_server=None
        try:server=self.processes.observe(plan['candidate_manifest'],healthy=False)
        except (life.LifecycleError,UpdateError) as error:
            if str(error)!='foreign_listener':raise
            old_server=self.processes.observe(plan['previous_manifest'],healthy=False)
        if server is not None:self.processes.idle(plan['candidate_manifest'],server)
        elif old_server is not None:self.processes.idle(plan['previous_manifest'],old_server)
        self.journal(plan,'rolling_back')
        def stop_services():
            self.journal(plan,'stopping_rollback_services')
            for label in (REMOTE,CONTROLLER):self.processes.stop(label)
        if server is not None:
            plan['rollback_server']=server;self.journal(plan,'quiescing_candidate')
            self.processes.stop_server(plan['candidate_manifest'],server,before_shutdown=stop_services)
        elif old_server is not None:
            plan['rollback_server']=old_server;self.journal(plan,'quiescing_previous_server')
            self.processes.stop_server(plan['previous_manifest'],old_server,before_shutdown=stop_services)
        else:
            stop_services()
            # A guardian can start between a no-listener check and bootout.
            # Re-admit that exact candidate before restoring previous plists.
            appeared=None
            try:appeared=self.processes.observe(plan['candidate_manifest'],healthy=False)
            except (life.LifecycleError,UpdateError) as error:
                if str(error)!='foreign_listener':raise
                self.processes.observe(plan['previous_manifest'],healthy=False)
            if appeared is not None:
                plan['rollback_server']=appeared;self.journal(plan,'quiescing_candidate')
                self.processes.stop_server(plan['candidate_manifest'],appeared)
        for label,path in plan['plists'].items(): atomic(path,bytes.fromhex(plan['before'][label]))
        for label in (CONTROLLER,REMOTE): self.processes.start(label,plan['plists'][label])
        self.journal(plan,'rollback_health_check')
        self.processes.healthy(plan['previous_manifest'],plan['previous_builds'],plan['previous_connector_health'])
        self.journal(plan,'rolled_back')
    def apply(self,path,expected_plan):
        with self.lock():
            if (self.state/'transaction.json').exists():
                previous=load_json(read(self.state/'transaction.json',private=True,maximum=TRANSACTION_LIMIT))
                require(previous['phase'] in ('committed','rolled_back','refused_before_switch'),'recovery_required')
                atomic(self.state/('history-'+uuid.uuid4().hex+'.json'),canonical(previous))
            plan,seal=self.inspect(path); require(seal==expected_plan,'plan_changed'); self.journal(plan,'prepared')
            services_changed=False
            try:
                require(self.inspect(path)[1]==seal,'plan_changed')
                self.journal(plan,'quiescing_server')
                def stop_services():
                    nonlocal services_changed
                    services_changed=True
                    self.journal(plan,'stopping_services')
                    for label in (REMOTE,CONTROLLER): self.processes.stop(label)
                self.processes.stop_server(plan['previous_manifest'],plan['previous_server'],before_shutdown=stop_services)
                self.journal(plan,'server_quiescent')
                # The live policy/state/credentials stay byte-identical. Only
                # these two plists choose already-staged candidate bindings.
                for label,out in plan['plists'].items(): atomic(out,bytes.fromhex(plan['after'][label]))
                self.journal(plan,'switched')
                for label in (CONTROLLER,REMOTE): self.processes.start(label,plan['plists'][label])
                self.journal(plan,'health_check')
                plan['candidate_server']=self.processes.healthy(plan['candidate_manifest'],plan['candidate_builds'],plan['connector_health'])
                self.journal(plan,'committed'); return 'committed'
            except Exception as error:
                if not services_changed:
                    self.journal(plan,'refused_before_switch');raise
                # Keep what stopped the switch: 'previous restored' alone says
                # nothing about why. Codes only, never a path or an output.
                plan['failure']={'during':plan.get('phase'),'error':type(error).__name__,
                                 'code':str(error) if isinstance(error,UpdateError) else getattr(error,'returncode',None)}
                self.restore(plan); raise UpdateError('update_failed_previous_restored') from None
    def recover(self):
        with self.lock():
            if not (self.state/'transaction.json').exists():return 'no_transaction'
            plan=load_json(read(self.state/'transaction.json',private=True,maximum=TRANSACTION_LIMIT));self.journal_owner(plan)
            if plan['phase'] in ('committed','rolled_back','refused_before_switch'):return plan['phase']
            if plan['phase'] in ('prepared','quiescing_server') and all(read(path,private=True).hex()==plan['before'][label] for label,path in plan['plists'].items()):
                self.processes.resume_server(plan['previous_server']);self.journal(plan,'refused_before_switch');return 'refused_before_switch'
            self.restore(plan);return 'rolled_back'
    def rollback(self):
        with self.lock():
            plan=load_json(read(self.state/'transaction.json',private=True,maximum=TRANSACTION_LIMIT)); require(plan['phase']=='committed','no_committed_update')
            self.restore(plan);return 'rolled_back'


def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('command',choices=['inspect','apply','recover','rollback'])
    for key in ('packet','state'):parser.add_argument('--'+key,type=Path,required=True)
    parser.add_argument('--baseline-sha256',required=True);parser.add_argument('--candidate',type=Path);parser.add_argument('--expected-plan')
    args=parser.parse_args(); updater=SupervisedUpdater(args.packet,args.baseline_sha256,args.state)
    if args.command=='inspect':
        plan,seal=updater.inspect(args.candidate); print(json.dumps({'plan_sha256':seal,'candidate_builds':plan['candidate_builds'],'service_changes':False,'rollback_protocol':plan['rollback_protocol']}))
    elif args.command=='apply': print(json.dumps({'status':updater.apply(args.candidate,args.expected_plan)}))
    else:print(json.dumps({'status':getattr(updater,args.command)()}))
if __name__=='__main__':main()
