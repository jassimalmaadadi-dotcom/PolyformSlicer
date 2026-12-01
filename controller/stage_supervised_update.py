"""Stage a signed schema-4 controller and separate v3 connector, never activate.
The explicit source overlay and fresh pairing are copied into a new owned root.
Current configuration, state, projects, authority, services and history stay put.
"""
import argparse
import ast
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
from .companion_supervised_update import baseline, remote_closure, candidate, CONTROLLER, REMOTE
from .companion_update import UpdateError, canonical, digest, read, load_json, require, hash_file, verify_signature


def private_write(path, raw):
    path=Path(path);path.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
    fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'wb') as stream:stream.write(raw)


def closed_copy(source, destination):
    source=Path(source).resolve(strict=True)
    for path in source.rglob('*'):
        if path.is_symlink():require(path.resolve(strict=True).is_relative_to(source),'external_runtime_link')
    shutil.copytree(source,destination,symlinks=True)
    # Materialize internal aliases in the NEW copy. The release verifier
    # intentionally forbids symlink payloads; none may point back to originals.
    for _ in range(32):
        links=[p for p in Path(destination).rglob('*') if p.is_symlink()]
        if not links:break
        require(len(links)<=10000,'runtime_link_budget')
        for path in links:
            os.readlink(path)  # Verify the entry is still a link before resolving its source.
            resolved=(source/path.relative_to(destination)).resolve(strict=True)
            require(resolved.is_relative_to(source),'external_runtime_link')
            if resolved.is_dir():
                require(not (source/path.relative_to(destination)).parent.is_relative_to(resolved),'recursive_runtime_link')
                path.unlink();shutil.copytree(resolved,path,symlinks=True)
            else:path.unlink();shutil.copy2(resolved,path)
    require(not any(p.is_symlink() for p in Path(destination).rglob('*')),'runtime_links_unresolved')


def runtime_sources(source):
    """Require the complete explicit local import closure, never mix old modules.
    The source root is a frozen composed snapshot supplied by the caller.
    """
    source=Path(source);queue=['controller.server.supervised_server','controller.remote_websocket_connector',
          'controller.companion_supervised_update','controller.stage_supervised_update',
          'controller.companion_legacy_migration','controller.companion_release'];seen=set();files={}
    while queue:
        name=queue.pop()
        if name in seen:continue
        seen.add(name);relative=Path(*name.split('.'));path=source/relative.with_suffix('.py')
        if not path.is_file():
            directory=source/relative;require(directory.is_dir(),'incomplete_runtime_source:'+name)
            path=directory/'__init__.py'
            if not path.is_file():continue
            package=name
        else:package=name.rsplit('.',1)[0]
        require(not path.is_symlink(),'source_symlink');raw=read(path);files[path.relative_to(source)]=raw
        for node in ast.walk(ast.parse(raw,filename=str(path))):
            names=[]
            if isinstance(node,ast.Import):names=[alias.name for alias in node.names]
            elif isinstance(node,ast.ImportFrom):
                module=importlib.util.resolve_name('.'*node.level+(node.module or ''),package) if node.level else node.module
                if module:
                    names=[module]
                    if node.module is None or (source/Path(*module.split('.'))).is_dir():names += [module+'.'+alias.name for alias in node.names if alias.name!='*']
            queue.extend(name for name in names if name=='controller' or name.startswith('controller.'))
    return files


# Files a connector keeps beside its host configuration. With a retained
# pairing they are copied byte for byte from the live connector; the direct
# link's identity and its off switch travel with them when present.
RETAINED_PAIRING=('gateway.json','host.json','host.endpoint')
RETAINED_OPTIONAL=('direct-cert.pem','direct-key.pem','direct.disabled')


def stage(packet, baseline_sha, source, pairing, output, signing_identity, team, version, *, runner=subprocess.run, signature=verify_signature,
          retain_pairing=False, accept_bridge_plugin=None):
    """`retain_pairing`: the owner's transition (10 Nov 2026). The candidate
    keeps the live connector's original pairing, so the relay and the iPad need
    no change on the day the Mac is updated. `pairing` must then be None."""
    previous=baseline(packet,baseline_sha,live=True,runner=runner);closure=remote_closure(previous)
    require((pairing is None)==bool(retain_pairing),'pairing_source_ambiguous')
    source=Path(source).resolve(strict=True);output=Path(output)
    live_private=Path(previous['jobs'][REMOTE]['program_arguments'][6]).parent
    pairing=live_private if retain_pairing else Path(pairing).resolve(strict=True)
    require(output.is_absolute() and output.parent.resolve()==output.parent and not output.exists(),'fresh_stage_required')
    require(version and version!='development' and len(version)<=64,'release_version_required')
    selected_sources=runtime_sources(source)
    old_manifest_path=Path(previous['jobs'][CONTROLLER]['program_arguments'][2]);old_manifest=load_json(read(old_manifest_path,private=True))
    require(old_manifest['schema_version']==4 and old_manifest['allow_start'] is True,'supervised_restart_policy_required')
    old_app=next(p for p in Path(previous['jobs'][CONTROLLER]['program_arguments'][0]).parents if p.suffix=='.app')
    require(output.is_relative_to(old_app.parent.parent) and not output.is_relative_to(old_app.parent),'separate_rebaselinable_runtime_required')
    if retain_pairing:
        # The live files themselves, at the paths the running connector uses.
        # Nothing is parsed beyond what proves they are the original pairing.
        require(Path(previous['jobs'][REMOTE]['program_arguments'][4])==live_private/'gateway.json' and
                Path(previous['jobs'][REMOTE]['program_arguments'][6])==live_private/'host.json','retained_pairing_layout_unsupported')
        require(read(pairing/'host.endpoint',private=True).decode().strip().endswith('/studio/v1/host'),'original_pairing_required')
        edge=None
    else:
        # Pairing retains the controller certificate and printer/controller target set.
        for name,key in [('controller.pem','cert'),('controller-key.pem','key')]:
            require(read(pairing/name,private=True)==read(old_manifest[key],private=True),'pairing_controller_identity_changed')
        old_gateway=load_json(read(previous['jobs'][REMOTE]['program_arguments'][4],private=True))
        new_gateway=load_json(read(pairing/'gateway.json',private=True));new_host=load_json(read(pairing/'host.json',private=True))
        require(new_gateway['targets']==old_gateway['targets'] and new_gateway['secret']!=new_host['secret'],'pairing_targets_or_credentials_invalid')
        require(read(pairing/'host.endpoint',private=True).decode().strip().endswith('/studio/v3/host'),'v3_pairing_required')
        edge=load_json(read(pairing/'edge-secrets.json',private=True))
        require(set(edge)=={'APP_AUTH_V3','HOST_AUTH_V3','LEGACY_DISABLED'} and all(isinstance(edge[key],str) and edge[key].startswith('Basic ') for key in ('APP_AUTH_V3','HOST_AUTH_V3')),'reviewed_edge_inputs_required')
    accepted=None
    if accept_bridge_plugin is not None:
        # The vendor replaced the plugin the status bridge loads. The operator
        # names the exact reviewed bytes and the developer who signed them;
        # nothing else of the bridge (path, helper, folders) may change.
        # Checked here, before anything is written.
        plugin_sha,plugin_team=accept_bridge_plugin;bridge=load_json(read(old_manifest['worker_config'],private=True)).get('bambu_bridge')
        require(isinstance(bridge,dict) and type(plugin_sha) is str and re.fullmatch(r'[0-9a-f]{64}',plugin_sha) is not None,'bridge_plugin_acceptance_invalid')
        require(bridge['plugin_sha256']!=plugin_sha,'bridge_plugin_already_accepted')
        # The vendor application's data folder may be a link to another disk.
        # The configured path stays as it is; the bytes it leads to today are
        # the ones reviewed, and the bridge re-checks them at every start.
        try:plugin_file=Path(bridge['plugin']).resolve(strict=True)
        except OSError:raise UpdateError('bridge_plugin_missing') from None
        require(hash_file(plugin_file)==plugin_sha,'bridge_plugin_differs_from_reviewed')
        try:signature(plugin_file,plugin_team)
        except (OSError,subprocess.SubprocessError):raise UpdateError('bridge_plugin_signature_invalid') from None
        accepted={'sha256':plugin_sha,'previous_sha256':bridge['plugin_sha256'],'team':plugin_team}
    output.mkdir(mode=0o700);private=output/'private';private.mkdir(mode=0o700)
    apps={CONTROLLER:output/'StudioControllerWorker.app',REMOTE:output/'StudioRemoteRuntime.app'}
    components={}; source_pins={}; kept=[]
    old_python=Path(previous['jobs'][REMOTE]['program_arguments'][0]);site=old_python.parent.parent/'lib/python3.12/site-packages'
    require((site/'websockets/__init__.py').is_file(),'qualified_websockets_dependency_missing')
    for label,app in apps.items():
        closed_copy(old_app,app)
        resources=app/'Contents/Resources';runtime=resources/'controller-runtime';server_source=runtime/'server-source'
        # Remove only the new copy's old server package. Each imported module
        # comes from the explicit composed snapshot and is sealed below.
        shutil.rmtree(server_source);server_source.mkdir()
        for relative,raw in sorted(selected_sources.items()):
            path=source/relative;source_pins[str(path)]=digest(raw)
            target=server_source/relative;target.parent.mkdir(parents=True,exist_ok=True);target.write_bytes(raw);target.chmod(0o400)
        require((server_source/'controller/companion_identity.py').is_file() and
                (server_source/'controller/server/service.py').is_file(),'complete_candidate_source_required')
        if label==REMOTE:
            required=('diagnostic_log.py','remote_access.py','remote_websocket.py','remote_websocket_connector.py',
                      'websocket_flow.py','lifecycle.py','remote_gateway_tls.py','companion_identity.py','companion_update.py')
            require(all((server_source/'controller'/name).is_file() for name in required),'complete_remote_source_required')
            # Copy the existing attested offline dependency, never invoke pip or
            # trust an unsealed executable's import search to locate code.
            target=runtime/'python/lib/python3.12/site-packages';target.mkdir(exist_ok=True,parents=True)
            # A retained pairing keeps the direct link too, so the whole
            # attested dependency set comes along (the direct link needs more
            # than websockets). The installer itself is never copied.
            packages=sorted(site.glob('websockets*')) if not retain_pairing else sorted(
                item for item in site.iterdir() if item.name!='__pycache__' and not item.name.startswith('pip'))
            for package in packages:
                require(not package.is_symlink() and (package.is_dir() or package.is_file()),'invalid_offline_websockets_package')
                if retain_pairing and (target/package.name).exists():
                    # The host's own Python already carries some of them (cffi,
                    # cryptography; its compiled files are signed, so they are
                    # not byte-identical to the venv's). The host's copy stands:
                    # nothing from the venv overwrites signed host code. The
                    # staged connector is then import-checked before any switch.
                    kept.append(package.name);continue
                require(not (target/package.name).exists(),'dependency_collision')
                if package.is_dir():closed_copy(package,target/package.name)
                else:shutil.copy2(package,target/package.name)
            info=plistlib.loads((app/'Contents/Info.plist').read_bytes());info['CFBundleIdentifier']='com.polyform.studio-remote-runtime'
            (app/'Contents/Info.plist').write_bytes(plistlib.dumps(info,sort_keys=True))
        identity_path=server_source/'controller/companion-build.json'
        if identity_path.exists():identity_path.unlink() # only this new copied candidate resource
        code={str(p.relative_to(app)):hash_file(p) for p in sorted(server_source.rglob('*')) if p.is_file()}
        identity={'build_id':digest(canonical({'baseline':baseline_sha,'role':label,'version':version,'code':code})),
                  'version':version,'client_min':1,'client_max':2,'remote_protocol':3,'data_read_min':1,'data_read_max':1,'data_write':1}
        identity_path.write_bytes(canonical(identity));identity_path.chmod(0o400)
        # Every Mach-O is signed before the outer app, including copied CPython
        # extension modules; no permission/signature bypass is attempted.
        magic={b'\xcf\xfa\xed\xfe',b'\xce\xfa\xed\xfe',b'\xfe\xed\xfa\xcf',b'\xfe\xed\xfa\xce',b'\xca\xfe\xba\xbe',b'\xca\xfe\xba\xbf'}
        for file in sorted(app.rglob('*')):
            if file.is_file() and not file.is_symlink():
                with file.open('rb') as stream:first=stream.read(4)
                if first in magic:runner(['/usr/bin/codesign','--force','--sign',signing_identity,str(file)],check=True,capture_output=True,timeout=30)
        interpreter=runtime/'python/bin/python3.12'
        manifest_path=private/'controller-manifest.json'
        bootstrap=resources/'controller-host.json';bootstrap.write_bytes(canonical({'schema_version':1,'interpreter':str(interpreter),
                    'interpreter_sha256':hash_file(interpreter),'manifest_path':str(manifest_path)}));bootstrap.chmod(0o600)
        runner(['/usr/bin/codesign','--force','--sign',signing_identity,str(app)],check=True,capture_output=True,timeout=30)
        signature(app,team)
        # Signed bundles may contain internal Python symlinks. Store only their
        # regular targets in the release; verify_signature covers link resources.
        require(not any(p.is_symlink() for p in app.rglob('*')),'release_requires_materialized_internal_links')
        files={str(p.relative_to(output)):hash_file(p) for p in sorted(app.rglob('*')) if p.is_file()}
        components[label]={'root':str(output),'app':str(app),'files':files,'identity':identity}
    app=apps[CONTROLLER];runtime=app/'Contents/Resources/controller-runtime';worker=load_json(read(old_manifest['worker_config'],private=True))
    old_executable=Path(worker['executable']);worker['executable']=str(app/old_executable.relative_to(old_app));worker['executable_sha256']=hash_file(worker['executable'])
    if accepted is not None:worker['bambu_bridge']={**worker['bambu_bridge'],'plugin_sha256':accepted['sha256']}
    worker_path=private/'worker-config.json';private_write(worker_path,canonical(worker))
    manifest=dict(old_manifest);manifest.update(source_root=str(runtime/'server-source'),interpreter=str(runtime/'python/bin/python3.12'),worker_config=str(worker_path))
    files={}
    def referenced_files(value):
        if isinstance(value,str):return {value} if Path(value).is_absolute() else set()
        if isinstance(value,dict):return set().union(*(referenced_files(item) for item in value.values())) if value else set()
        if isinstance(value,list):return set().union(*(referenced_files(item) for item in value)) if value else set()
        return set()
    # Nested report/LAN/bridge helpers and qualification documents are kept at
    # their existing reviewed paths. Retain their original seals even when the
    # file also happened to reside inside the old controller bundle.
    preserved=referenced_files(worker)|{str(old_manifest[key]) for key in ('config','cert','key')}
    for name,seal in old_manifest['files'].items():
        if name==old_manifest['worker_config']:continue
        if name in preserved:files[name]=seal
        if Path(name).is_relative_to(old_manifest['source_root']):continue # replaced by complete current source_files
        path=Path(name)
        if path.is_relative_to(old_app):
            path=app/path.relative_to(old_app);files[str(path)]={'sha256':hash_file(path),'private':False}
        else:files[name]=seal
    files[str(worker_path)]={'sha256':hash_file(worker_path),'private':True}
    manifest['files']=files;manifest['source_files']={str(p):{'sha256':hash_file(p),'private':False} for p in sorted((runtime/'server-source').rglob('*')) if p.is_file()}
    manifest_path=private/'controller-manifest.json';private_write(manifest_path,canonical(manifest))
    remote_private=private/'remote';remote_private.mkdir(mode=0o700)
    if retain_pairing:
        for name in RETAINED_PAIRING:private_write(remote_private/name,read(pairing/name,private=True))
        for name in RETAINED_OPTIONAL:
            if (pairing/name).exists():private_write(remote_private/name,read(pairing/name,private=True))
    else:
        for name in ('gateway.json','host.json','host.endpoint','controller.pem','controller-key.pem'):private_write(remote_private/name,read(pairing/name,private=True))
        # Migration has its own concrete edge input. Never overwrite the prepared
        # final-retirement input or remove the existing APP_AUTH/HOST_AUTH secrets.
        private_write(remote_private/'edge-secrets-migration.json',canonical({**edge,'LEGACY_DISABLED':'false'}))
    plists={}
    for label in (CONTROLLER,REMOTE):
        definition=plistlib.loads(read(previous['jobs'][label]['rollback_plist'],private=True))
        if label==CONTROLLER:definition['ProgramArguments']=[worker['executable'],'--controller-host-manifest',str(manifest_path)]
        else:
            runtime=apps[REMOTE]/'Contents/Resources/controller-runtime'
            definition['ProgramArguments']=[str(runtime/'python/bin/python3.12'),'-m','controller.remote_websocket_connector',
                 '--gateway-config',str(remote_private/'gateway.json'),'--host-config',str(remote_private/'host.json')]
            definition['WorkingDirectory']=str(runtime/'server-source')
        dest=private/(label+'.plist');private_write(dest,plistlib.dumps(definition,sort_keys=True));plists[label]=str(dest)
    release_path=output/'release.json';private_write(release_path,canonical({'schema_version':1,'team_id':team,'components':components}))
    candidate_path=output/'candidate.json';private_files={str(p):hash_file(p) for p in private.rglob('*') if p.is_file()}
    value={'schema_version':1,'kind':'studio_supervised_update_candidate','release':str(release_path),'controller_manifest':str(manifest_path),
           'plists':plists,'private_files':private_files,'connector_health':str(remote_private/'connector-health.json'),'data_schema':1,
           'rollback_protocol':'original_pairing_retained' if retain_pairing else 'legacy_and_v3_retained_until_owner_acceptance'}
    if accepted is not None:value['bridge_plugin_accepted']=accepted
    private_write(candidate_path,canonical(value));candidate(candidate_path,previous,signature=signature)
    private_write(output/'preparation.json',canonical({'status':'SIGNED_STAGED_NOT_RUNTIME_QUALIFIED_NOT_ACTIVATED','baseline_sha256':baseline_sha,
                'source_pins':source_pins,'legacy_python_closure':closure,'candidate_sha256':hash_file(candidate_path),'service_changes':False,
                'host_dependencies_kept':sorted(kept),'bridge_plugin_accepted':accepted,
                'required_gates':['same candidate component tests and signed-host launch qualification',
                                  'original pairing retained: relay and iPad unchanged' if retain_pairing else 'v3 Worker and iPad pairing tuple; retain legacy rollback route',
                                  'review concrete inspect plan digest before apply','actual controller/connector health and physical acceptance']}))
    return {'candidate':str(candidate_path),'staged':True,'runtime_qualified':False,'service_changes':False}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for key in ('packet','source','output'):parser.add_argument('--'+key,type=Path,required=True)
    choice=parser.add_mutually_exclusive_group(required=True)
    choice.add_argument('--pairing',type=Path,help='a freshly prepared v3 pairing')
    choice.add_argument('--retain-pairing',action='store_true',help="keep the live connector's original pairing (no relay or iPad change)")
    for key in ('baseline-sha256','signing-identity','team','version'):parser.add_argument('--'+key,required=True)
    parser.add_argument('--accept-bridge-plugin-sha256',help="the reviewed fingerprint of the vendor's updated bridge plugin")
    parser.add_argument('--accept-bridge-plugin-team',help='the developer team that must have signed that plugin')
    a=parser.parse_args()
    if (a.accept_bridge_plugin_sha256 is None)!=(a.accept_bridge_plugin_team is None):parser.error('--accept-bridge-plugin-sha256 and --accept-bridge-plugin-team go together')
    accept=None if a.accept_bridge_plugin_sha256 is None else (a.accept_bridge_plugin_sha256,a.accept_bridge_plugin_team)
    print(json.dumps(stage(a.packet,a.baseline_sha256,a.source,a.pairing,a.output,a.signing_identity,a.team,a.version,retain_pairing=a.retain_pairing,accept_bridge_plugin=accept)))
if __name__=='__main__':main()
