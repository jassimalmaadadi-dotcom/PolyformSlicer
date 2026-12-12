"""Read-only adoption/repair packet for the pre-updater owner installation.

Uses exact current launchd definitions, executable identities, signatures and
source/config seals. Copies only LaunchAgent plists to mode-0600 rollback files.
Never reads project/history directories, prints credentials, rewrites private
configuration, starts a service, or pretends legacy API1 is a qualified v3 build.
A matched signed candidate and explicit reviewed cutover are separate gates.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
from .companion_update import canonical, digest, load_json, require

LABELS=('com.polyform.studio.controller','com.polyform.studio.remote')

def file_seal(path):
    path=Path(path);resolved=path.resolve(strict=True);info=resolved.stat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid==os.geteuid() and not info.st_mode & 0o022,'unsafe_owned_file')
    value=hashlib.sha256()
    with resolved.open('rb') as source:
        while chunk:=source.read(1024*1024):value.update(chunk)
        after=os.fstat(source.fileno())
        require((after.st_ino,after.st_size,after.st_mtime_ns)==(info.st_ino,info.st_size,info.st_mtime_ns),'file_changed_during_inspection')
    return {'path':str(path),'resolved':str(resolved),'sha256':value.hexdigest(),'bytes':info.st_size,'mode':oct(stat.S_IMODE(info.st_mode))}

def signature(path, runner=subprocess.run):
    verified=runner(['/usr/bin/codesign','--verify','--deep','--strict',str(path)],capture_output=True,text=True,timeout=30)
    result=runner(['/usr/bin/codesign','-dv','--verbose=4',str(path)],capture_output=True,text=True,timeout=15)
    fields={}
    for line in result.stderr.splitlines():
        if '=' in line:
            key,value=line.split('=',1)
            if key in ('Identifier','TeamIdentifier','CDHash','Signature'):fields[key]=value
    return {'path':str(path),'verified':verified.returncode==0,'exit':verified.returncode,'identity':fields}

def snapshot(home, output, *, runner=subprocess.run):
    home=Path(home).resolve(strict=True);root=home/'Library/Application Support/Polyform Studio Controller';output=Path(output)
    require(output.is_absolute() and output.parent.resolve()==output.parent and not output.exists(),'fresh_packet_required')
    output.mkdir(mode=0o700);rollback=output/'rollback';rollback.mkdir(mode=0o700)
    files={};jobs={};signatures=[];manifest_comparison=[]
    for label in LABELS:
        path=home/'Library/LaunchAgents'/(label+'.plist');require(path.resolve()==path,'symlink_launch_definition');seal=file_seal(path);raw=path.read_bytes();definition=plistlib.loads(raw)
        require(definition.get('Label')==label and isinstance(definition.get('ProgramArguments'),list),'foreign_launch_definition')
        args=definition['ProgramArguments'];require(args and Path(args[0]).is_relative_to(root),'foreign_program')
        live=runner(['/bin/launchctl','print','gui/'+str(os.geteuid())+'/'+label],capture_output=True,text=True,timeout=10)
        require(live.returncode==0,'live_service_unavailable')
        fields={}
        for key in ('path','program','pid'):
            match=re.search(r'(?m)^\s*'+key+r' = (.+)$',live.stdout);require(match is not None,'live_identity_unavailable');fields[key]=match[1].strip()
        match=re.search(r'(?ms)^\s*arguments = \{\n(.*?)^\s*\}',live.stdout)
        require(match is not None,'live_arguments_unavailable')
        live_args=[line.strip() for line in match[1].splitlines() if line.strip()]
        require(fields['path']==str(path) and fields['program']==args[0] and live_args==args and 'state = running' in live.stdout,'live_definition_mismatch')
        target=rollback/(label+'.plist');target.write_bytes(raw);target.chmod(0o600)
        files[str(path)]=seal;files[args[0]]=file_seal(args[0])
        jobs[label]={'plist':str(path),'rollback_plist':str(target),'plist_sha256':seal['sha256'],
                     'program_arguments':args,'working_directory':definition.get('WorkingDirectory'),
                     'process_type':definition.get('ProcessType'),'pid':int(fields['pid']),
                     'runtime_root':str(Path(args[0]).relative_to(root).parts[0]),'observed_running':True}
        if label.endswith('.controller'):
            require(args[1]=='--controller-host-manifest' and len(args)==3,'legacy_controller_shape_changed')
            manifest_path=Path(args[2]);manifest=load_json(manifest_path.read_bytes());files[str(manifest_path)]=file_seal(manifest_path)
            require(manifest.get('schema_version')==4,'legacy_controller_schema_changed')
            app=next(parent for parent in Path(args[0]).parents if parent.suffix=='.app');signatures.append(signature(app,runner))
            for name in ('config','worker_config','cert','key','interpreter'):
                files[manifest[name]]=file_seal(manifest[name])
            for table in ('files','source_files'):
                for name,expected in manifest[table].items():
                    actual=files.setdefault(name,file_seal(name))
                    expected_hash=expected['sha256'] if isinstance(expected,dict) else expected
                    if actual['sha256']!=expected_hash:manifest_comparison.append({'path':name,'table':table,'expected':expected_hash,'actual':actual['sha256']})
            jobs[label]['preserved_bindings']={key:manifest[key] for key in ('source_root','interpreter','config','worker_config','cert','key','state','bind','port','tls_host','controller_id','startup_recovery','actuation_policy')}
        else:
            require(args[1:3]==['-m','controller.remote_websocket_connector'] and len(args)==7 and args[3]=='--gateway-config' and args[5]=='--host-config','legacy_remote_shape_changed')
            signatures.append(signature(Path(args[0]).resolve(),runner))
            for name in (args[4],args[6],str(Path(args[6]).with_suffix('.endpoint'))):files[name]=file_seal(name)
            source=Path(definition['WorkingDirectory'])/'controller'
            require(source.is_relative_to(root),'remote_source_changed')
            for path in sorted(source.glob('*.py')):files[str(path)]=file_seal(path)
            jobs[label]['preserved_bindings']={'gateway_config':args[4],'host_config':args[6],'endpoint':str(Path(args[6]).with_suffix('.endpoint'))}
    signature_ok=all(value['verified'] for value in signatures)
    baseline={'schema_version':1,'kind':'studio_legacy_runtime_attestation','utc':datetime.datetime.now(datetime.timezone.utc).isoformat(),
              'jobs':jobs,'files':files,'signatures':signatures,'manifest_mismatches':manifest_comparison,
              'legacy_rollback_baseline_verified':signature_ok and not manifest_comparison,
              'source_is_release_v3':False,'candidate_or_live_changes':False}
    baseline_bytes=canonical(baseline);baseline_path=output/'baseline.json';baseline_path.write_bytes(baseline_bytes);baseline_path.chmod(0o600)
    plan={'schema_version':1,'baseline_sha256':digest(baseline_bytes),'status':'candidate_and_protocol_cutover_required' if baseline['legacy_rollback_baseline_verified'] else 'repair_required',
          'candidate_source':{'controller_mode':'preserve supervised host wrapper and schema4 admission; do not substitute native fresh-install mode',
                              'remote_mode':'signed separate v3 connector with pinned gateway TLS and independent relay admission'},
          'required_candidate_checks':['same controller_id, state directory, printer selection, recovery and actuation policy',
              'signed app and interpreter; all code/input seals; compatible current-schema reads and writes',
              'staged schema3 pairing, Mac-only gateway secret and relay-only edge credentials; never rewrite active config during preparation',
              'paired iPad/Worker/Mac protocol matrix and whole-tuple rollback including explicit legacy retirement',
              'fresh source/plist/signature recheck immediately before any approved switch'],
          'rollback':{'plists':{label:jobs[label]['rollback_plist'] for label in LABELS},'preserve_all_runtime_roots':True,
                      'preserve_projects_settings_ledger_history':True,'restore_protocol_tuple_required':True},
          'authorization':{'live_switch_performed':False,'required_review_digest':digest(baseline_bytes),
                           'owner_review_covers':'these exact current bindings and rollback files; candidate switch needs its own final qualified digest'},
          'blockers':[] if baseline['legacy_rollback_baseline_verified'] else ['current signature or manifest seals require repair before automatic upgrade']}
    plan_path=output/'migration-plan.json';plan_path.write_bytes(canonical(plan));plan_path.chmod(0o600)
    return {'packet':str(output),'baseline_sha256':digest(baseline_bytes),'status':plan['status'],'files_checked':len(files),
            'manifest_mismatches':len(manifest_comparison),'signatures_verified':signature_ok,'service_changes':False}

def verify(packet, expected_digest, *, runner=subprocess.run):
    raw=(Path(packet)/'baseline.json').read_bytes();require(digest(raw)==expected_digest,'baseline_review_changed')
    baseline=load_json(raw);require(baseline['legacy_rollback_baseline_verified'],'repair_required')
    for name,expected in baseline['files'].items():
        actual=file_seal(name)
        require(all(actual[key]==expected[key] for key in ('resolved','sha256','bytes','mode')),'legacy_baseline_changed')
    for label,job in baseline['jobs'].items():
        backup=Path(job['rollback_plist']);require(backup.stat().st_mode&0o777==0o600 and digest(backup.read_bytes())==job['plist_sha256'],'rollback_plist_changed')
        live=runner(['/bin/launchctl','print','gui/'+str(os.geteuid())+'/'+label],capture_output=True,text=True,timeout=10)
        args=re.search(r'(?ms)^\s*arguments = \{\n(.*?)^\s*\}',live.stdout)
        require(live.returncode==0 and 'state = running' in live.stdout and args is not None and
                [line.strip() for line in args[1].splitlines() if line.strip()]==job['program_arguments'],'live_definition_mismatch')
    for saved in baseline['signatures']:
        actual=signature(saved['path'],runner)
        require(actual['verified'] and actual['identity']==saved['identity'],'legacy_signature_changed')
    return {'baseline_unchanged':True,'baseline_sha256':expected_digest,'service_changes':False,'candidate_qualified':False}

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--home',type=Path,default=Path.home())
    group=parser.add_mutually_exclusive_group(required=True);group.add_argument('--output',type=Path);group.add_argument('--verify',type=Path)
    parser.add_argument('--expected-baseline')
    args=parser.parse_args()
    result=snapshot(args.home,args.output) if args.output else verify(args.verify,args.expected_baseline)
    print(json.dumps(result))
if __name__=='__main__':main()
