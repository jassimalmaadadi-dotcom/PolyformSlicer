"""Copy explicit offline runtime inputs into an INACTIVE candidate before signing.

No download, pip, signing, launchctl or service execution. The supplied Python
payload must already be self-contained, including websockets. Runtime admission
later checks the final app signature and every bundled payload file hash.
"""
import argparse
import hashlib
from importlib.util import source_from_cache
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
from .fresh_install import require, qualified_file, canonical, write_once


def tree(source):
    source=Path(source)
    require(source.resolve(strict=True)==source and source.is_dir(),'source_invalid')
    total=0
    for path in source.rglob('*'):
        info=path.lstat()
        require(not path.is_symlink() and info.st_uid==os.geteuid() and not info.st_mode & 0o022 and
                (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)), 'source_unqualified')
        if path.is_file():total+=info.st_size
        require(total<=2<<30,'source_too_large')
    return source


def qualify_python(root, relative, runner=subprocess.run):
    """Import-only offline admission; no sockets, pip or package downloads.

    Reject payloads whose imports depend on a developer home or whose Mach-O
    load commands link to external frameworks. Ignore LC_ID_DYLIB install IDs;
    bound loader/rpath expansion to this payload and require dependencies. The
    import probe verifies dyld resolution for the required production modules.
    """
    root=Path(root); python=root/relative
    probe="import json,sys,ssl,sqlite3,websockets;print(json.dumps({'executable':sys.executable,'prefix':sys.prefix,'base_prefix':sys.base_prefix,'path':sys.path,'modules':[ssl.__file__,sqlite3.__file__,websockets.__file__]}))"
    result=runner([str(python),'-I','-B','-c',probe],cwd=root,check=True,stdin=subprocess.DEVNULL,
                  stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=30,
                  env={'PATH':'/usr/bin:/bin','LC_ALL':'C','PYTHONDONTWRITEBYTECODE':'1'})
    require(len(result.stdout)<=65536,'runtime_probe_invalid');value=json.loads(result.stdout)
    require(set(value)=={'executable','prefix','base_prefix','path','modules'},'runtime_probe_invalid')
    for path in [value['executable'],value['prefix'],value['base_prefix'],*value['path'],*value['modules']]:
        require(type(path) is str and Path(path).is_absolute() and Path(path).resolve().is_relative_to(root),'runtime_not_self_contained')
    magic={b'\xcf\xfa\xed\xfe',b'\xfe\xed\xfa\xcf',b'\xca\xfe\xba\xbe',b'\xbe\xba\xfe\xca'}
    images={}
    for path in root.rglob('*'):
        if not path.is_file():continue
        with path.open('rb') as stream:header=stream.read(4)
        if header not in magic:continue
        raw=runner(['/usr/bin/otool','-l',str(path)],check=True,stdin=subprocess.DEVNULL,
                   stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=15,
                   env={'PATH':'/usr/bin:/bin','LC_ALL':'C'}).stdout.decode('utf-8')
        require(len(raw)<=1048576,'runtime_link_invalid')
        command=None;loads=[];rpaths=[]
        for line in raw.splitlines():
            line=line.strip()
            if line.startswith('cmd '):command=line[4:]
            elif line.startswith('name ') and command in {'LC_LOAD_DYLIB','LC_LOAD_WEAK_DYLIB','LC_REEXPORT_DYLIB','LC_LOAD_UPWARD_DYLIB','LC_LAZY_LOAD_DYLIB'}:
                loads.append(line[5:].rsplit(' (offset ',1)[0])
            elif line.startswith('path ') and command=='LC_RPATH':rpaths.append(line[5:].rsplit(' (offset ',1)[0])
        # LC_ID_DYLIB is the image's install identity, not a load dependency.
        images[path]=(loads,rpaths)
    def system(path):return path.startswith(('/usr/lib/','/System/Library/'))
    def expand(path,image):
        if path.startswith('@loader_path/') : value=image.parent/path[len('@loader_path/'):]
        elif path.startswith('@executable_path/'):value=python.parent/path[len('@executable_path/'):]
        else:require(False,'runtime_external_dependency')
        value=value.resolve();require(value.is_relative_to(root),'runtime_external_dependency');return value
    runpaths=[]
    for image,(_,paths) in images.items():
        for path in paths:
            if system(path):runpaths.append(Path(path))
            else:runpaths.append(expand(path,image))
    for image,(loads,_) in images.items():
        for dependency in loads:
            if system(dependency):continue
            if dependency.startswith('@rpath/'):
                suffix=dependency[len('@rpath/'):]
                require(suffix and '..' not in Path(suffix).parts and any(
                    system(str(base/suffix)) or (base/suffix).is_file() for base in runpaths),'runtime_unresolved_rpath')
            else:require(expand(dependency,image).is_file(),'runtime_missing_dependency')
    return {'schema_version':1,'imports':['ssl','sqlite3','websockets'],'relocated':True,'external_dependencies':False}


def redundant_bytecode(directory, names):
    """Ignore caches with source available. Preserve sourceless modules."""
    ignored = []
    for name in names:
        path = Path(directory) / name
        if path.suffix != '.pyc' or not path.is_file():
            continue
        try:
            source = Path(source_from_cache(str(path)))
        except ValueError:
            source = path.with_suffix('.py')
        if source.is_file():
            ignored.append(name)
    return ignored


def stage(app, python_payload, native, output, *, python_relative, team, qualifier=qualify_python):
    import re
    app,python_payload,native=map(Path,(app,python_payload,native));output=Path(output)
    tree(app);tree(python_payload)
    require(not output.exists() and not output.is_symlink() and output.parent.resolve(strict=True)==output.parent,'fresh_output_required')
    require(re.fullmatch(r'[A-Z0-9]{10}',team) and Path(python_relative).parts and
            not Path(python_relative).is_absolute() and '..' not in Path(python_relative).parts,'runtime_manifest_invalid')
    require((python_payload/python_relative).is_file(),'python_missing')
    output.mkdir(mode=0o700);target=output/'StudioPrinterLink.app';shutil.copytree(app,target)
    root=target/'Contents/Resources/FreshRuntime';require(not root.exists(),'runtime_already_bundled');root.mkdir()
    shutil.copytree(python_payload,root/'python',ignore=redundant_bytecode)
    qualification=qualifier(root/'python',python_relative)
    require(qualification=={'schema_version':1,'imports':['ssl','sqlite3','websockets'],'relocated':True,'external_dependencies':False},'runtime_unqualified')
    source=root/'source/controller';source.mkdir(mode=0o700, parents=True)
    for path in (native/'controller').glob('*.py'):shutil.copy2(path,source/path.name)
    server=source/'server';server.mkdir()
    for path in (native/'controller/server').glob('*.py'):shutil.copy2(path,server/path.name)
    # Identity is sealed inside the candidate before signing; it names exact
    # source content instead of trusting the marketing version alone.
    info = plistlib.loads((target/'Contents/Info.plist').read_bytes())
    source_seal = {str(p.relative_to(target)):qualified_file(p) for p in sorted(target.rglob('*')) if p.is_file() and '_CodeSignature' not in p.parts}
    build = {'build_id':hashlib.sha256(canonical(source_seal)).hexdigest(),
             'version':info.get('StudioReleaseDisplayVersion') or (str(info.get('CFBundleShortVersionString','unknown'))+' ('+str(info.get('CFBundleVersion','unknown'))+')'),
             'client_min':1,'client_max':2,'remote_protocol':3,'data_read_min':1,'data_read_max':1,'data_write':1}
    write_once(source/'companion-build.json',canonical(build))
    require((server/'native_server.py').exists() and (source/'fresh_install.py').exists(),'source_incomplete')
    manifest={'schema_version':1,'kind':'studio_fresh_runtime','team':team,'python':'python/'+python_relative,
              'files':{str(p.relative_to(root)):qualified_file(p) for p in root.rglob('*') if p.is_file()}}
    (root/'manifest.json').write_bytes(canonical(manifest))
    info=target/'Contents/Info.plist';value=plistlib.loads(info.read_bytes());value['StudioFreshSetupAvailable']=True
    # Keep an existing managed context path: that owner stays on the managed
    # flow. No paths or secrets for a fresh user are embedded in the bundle.
    info.write_bytes(plistlib.dumps(value,sort_keys=False))
    return {'staged':True,'app':str(target),'requires_signing':True,'activated':False,'printer_actions':0}


def seal_runtime(app, *, team, builds_root, qualifier=qualify_python):
    """Explicit inactive-candidate step AFTER nested signing, BEFORE outer signing.

    No signing, install or activation is performed here. The build root guard
    prevents this helper being used on an installed application. Recompute all
    seals because nested Mach-O signing changes those files' bytes.
    """
    import uuid
    app=Path(app);tree(app)
    builds=Path(builds_root)
    require(builds.is_absolute() and builds.resolve(strict=True) == builds and builds.is_dir() and
            builds != Path(builds.anchor) and app != builds and app.is_relative_to(builds) and
            app.suffix == '.app' and not any(parent.suffix == '.app' for parent in app.parents) and
            all(parent.name != 'Applications' for parent in (builds, *builds.parents)),
            'inactive_candidate_required')
    root=app/'Contents/Resources/FreshRuntime';manifest=root/'manifest.json'
    value=json.loads(manifest.read_bytes())
    require(set(value)=={'schema_version','kind','team','python','files'} and value['schema_version']==1 and
            value['kind']=='studio_fresh_runtime' and value['team']==team,'runtime_manifest_invalid')
    relative=Path(value['python'])
    require(relative.parts and relative.parts[0]=='python' and not relative.is_absolute() and '..' not in relative.parts,'runtime_manifest_invalid')
    qualifier(root/'python',str(Path(*relative.parts[1:])))
    value['files']={str(p.relative_to(root)):qualified_file(p) for p in root.rglob('*') if p.is_file() and p!=manifest}
    raw=canonical(value);temporary=root/('.manifest-'+str(uuid.uuid4()))
    fd=os.open(temporary,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW|os.O_CLOEXEC,0o644)
    try:
        with os.fdopen(fd,'wb') as stream:stream.write(raw);stream.flush();os.fsync(stream.fileno())
        os.replace(temporary,manifest)
        directory=os.open(root,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
        try:os.fsync(directory)
        finally:os.close(directory)
    finally:
        if temporary.exists():temporary.unlink()
    return {'sealed':True,'requires_outer_signing':True,'activated':False,'runtime_sha256':__import__('hashlib').sha256(raw).hexdigest()}


def main():
    p=argparse.ArgumentParser();p.add_argument('--app',type=Path,required=True);p.add_argument('--python-payload',type=Path,required=True)
    p.add_argument('--native',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--python-relative',required=True);p.add_argument('--team',required=True);a=p.parse_args()
    print(json.dumps(stage(a.app,a.python_payload,a.native,a.output,python_relative=a.python_relative,team=a.team),sort_keys=True))
if __name__=='__main__':main()
