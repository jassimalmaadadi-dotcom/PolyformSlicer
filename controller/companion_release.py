"""Prepare release/update metadata without launching or changing any service.
Seal an already-signed staged app, or register an installed signed Companion for
explicit `controller.companion_update inspect/apply/recover/rollback` commands.
"""
import argparse
from pathlib import Path
import plistlib
from .companion_identity import identity
from .companion_update import read, load_json, canonical, require, release, verify_signature, hash_file
from .fresh_install import write_once, LABEL, REMOTE_LABEL

def seal(app, output, team, *, signature=verify_signature):
    app=Path(app);output=Path(output)
    require(app.is_absolute() and app.resolve()==app and app.suffix=='.app','signed_app_required')
    signature(app,team)
    files={}
    for path in sorted(app.rglob('*')):
        require(not path.is_symlink(),'payload_symlink')
        if path.is_file():files[str(path.relative_to(app.parent))]=hash_file(path)
    identities=[app.parent/name for name in files if name.endswith('/companion-build.json')]
    require(len(identities)==1,'identity_required')
    component={'root':str(app.parent),'app':str(app),'files':files,'identity':identity(identities[0])}
    value={'schema_version':1,'team_id':team,'components':{label:component for label in (LABEL,REMOTE_LABEL)}}
    write_once(output,canonical(value));release(output,signature)
    return {'release':str(output),'build_id':component['identity']['build_id'],'service_changes':False}

def register(manifest_path, release_path, launch_agents, output, *, signature=verify_signature):
    manifest=load_json(read(manifest_path,private=True));qualified,_=release(release_path,signature)
    require(set(qualified['components'])=={LABEL,REMOTE_LABEL},'fresh_companion_required')
    require({c['app'] for c in qualified['components'].values()}=={manifest['app']},'installed_release_mismatch')
    definitions={}
    for label in qualified['components']:
        path=Path(launch_agents)/(label+'.plist');definition=plistlib.loads(read(path,private=True))
        args=definition.get('ProgramArguments',[])
        require(definition.get('Label')==label and 'controller.server.native_server' in args and
                '--manifest' in args and args[args.index('--manifest')+1]==str(manifest_path),'foreign_service')
        component=qualified['components'][label];program=Path(args[0])
        require(program.is_relative_to(component['root']) and str(program.relative_to(component['root'])) in component['files'],'foreign_service')
        definitions[label]=str(path)
    schema=next(iter(qualified['components'].values()))['identity']['data_write']
    health={LABEL:{'kind':'controller_https','config':manifest['config'],'host':manifest['tls_host'],'port':manifest['port'],
                   'certificate':manifest['cert'],'certificate_sha256':manifest['certificate_pin']},
            REMOTE_LABEL:{'kind':'connector_file','path':str(Path(manifest_path).parent/'connector-health.json')}}
    write_once(output,canonical({'current_release':str(release_path),'plists':definitions,'data_schema':schema,'health':health}))
    return {'installation':str(output),'service_changes':False}

def main():
    parser=argparse.ArgumentParser(description=__doc__);commands=parser.add_subparsers(dest='command',required=True)
    command=commands.add_parser('seal');command.add_argument('--app',type=Path,required=True);command.add_argument('--team',required=True)
    command=commands.add_parser('register');command.add_argument('--manifest',type=Path,required=True);command.add_argument('--release',type=Path,required=True);command.add_argument('--launch-agents',type=Path,required=True)
    for command in commands.choices.values():command.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    result=seal(args.app,args.output,args.team) if args.command=='seal' else register(args.manifest,args.release,args.launch_agents,args.output)
    print(canonical(result).decode())
if __name__=='__main__':main()
