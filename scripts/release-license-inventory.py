#!/usr/bin/env python3
"""Build a private review packet from *qualified device inputs*, never from a home-directory scan.
Does not grant rights or package credentials. Upstream patches and included notices are hash checked.
"""
import argparse, hashlib, json, shutil, subprocess
from pathlib import Path

def digest(path):
    h=hashlib.sha256()
    with path.open('rb') as f:
        for part in iter(lambda:f.read(1048576), b''): h.update(part)
    return h.hexdigest()

def verified(path, expected):
    path=Path(path)
    if not path.is_file() or digest(path)!=expected: raise ValueError('Input failed qualification: '+path.name)
    return path

def main():
    p=argparse.ArgumentParser(); p.add_argument('device_overlay',type=Path);p.add_argument('upstream',type=Path);p.add_argument('output',type=Path);a=p.parse_args()
    root=Path(__file__).resolve().parents[1]
    overlay=json.loads(a.device_overlay.read_text())
    if not overlay.get('qualified_link') or overlay['platform']!='device':raise ValueError('Expected a qualified device overlay')
    base=json.loads(verified(overlay['base_contract'],overlay['base_contract_sha256']).read_text())
    upstream=subprocess.check_output(['git','-C',a.upstream,'rev-parse','HEAD'],text=True).strip()
    if upstream!=base['source_commit'] or upstream!=overlay['source_commit']:raise ValueError('Engine revision mismatch')
    rows=[];patches=[]; copies=[]
    linked={v.removeprefix('-Wl,-force_load,') for v in overlay['app_link_flags'] if v.endswith('.a')}
    for lib in base['archives']:
        f=verified(lib['path'],lib['sha256'])
        if str(f) in linked:rows.append({'file':f.name,'sha256':lib['sha256']})
    modern=verified(overlay['modern_archive']['path'],overlay['modern_archive']['sha256'])
    expected_paths={obj['path'] for obj in base['archives'] if obj['path'] in linked}
    if overlay.get('link_provider')!='SwiftPM PrinterOpenSSL binary target':raise ValueError('Unexpected TLS link provider')
    if expected_paths!=linked:raise ValueError('Device link flags and inventory differ')
    rows.append({'file':modern.name,'sha256':digest(modern)})
    for x in base['reviewed_upstream_overlays']:
        changed=verified(x['path'],x['sha256']); patch=verified(x['patch'],x['patch_sha256'])
        patch_name=x['patch_sha256'][:12]+'-'+patch.name
        patches.append({'file':changed.name,'before':x['baseline_sha256'],'after':x['sha256'],'patch':patch_name,'patch_sha256':x['patch_sha256']});copies.append((patch,'patches/'+patch_name))
    notices=[(a.upstream/'LICENSE','notices/BambuStudio-LICENSE.txt')]
    for d in [root/'Studio/Resources/ThirdPartyNotices',root/'Packages/PrinterFileTransfer/Licenses']:
        notices.extend((x,'notices/'+x.name) for x in sorted(d.iterdir()) if x.is_file())
    copies.extend(notices)
    copies=list(dict.fromkeys(copies))
    if len({dest for _,dest in copies})!=len(copies):raise ValueError('Conflicting packet names')
    native_files=[{'file':Path(k).name,'sha256':v} for k,v in base['native_sources'].items() if verified(k,v)]
    bundle={'scope':'private link-input evidence, not legal clearance or complete corresponding source','engine_commit':upstream,'base_device_contract_sha256':overlay['base_contract_sha256'],'linked_archives':rows,'native_adapter_inputs':native_files,'engine_modifications':patches,'staged_notices':[{'file':name,'sha256':digest(x)} for x,name in notices]}
    a.output.mkdir(parents=True,exist_ok=False)
    for src,dest in copies:
        target=a.output/dest;target.parent.mkdir(exist_ok=True);shutil.copyfile(src,target)
    (a.output/'inventory.json').write_text(json.dumps(bundle,indent=2)+'\n')
    print(f'{len(rows)} archive inputs, {len(patches)} engine patches, {len(notices)} notices.')
if __name__=='__main__':main()
