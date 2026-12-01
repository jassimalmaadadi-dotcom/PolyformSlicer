"""Stage a separate private remote runtime. Does not start or replace services."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess


def stage(native, pairing, runtime, interpreter):
    if runtime.exists(): raise ValueError('runtime_exists')
    runtime.mkdir(mode=0o700)
    source=runtime/'source/controller';source.mkdir(mode=0o700,parents=True)
    files=['diagnostic_log.py','remote_access.py','remote_websocket.py','remote_websocket_connector.py','websocket_flow.py','lifecycle.py','remote_gateway_tls.py','companion_identity.py','companion_update.py']
    hashes={}
    for name in files:
        dest=source/name;shutil.copy2(native/'controller'/name,dest);dest.chmod(0o400)
        hashes['source/controller/'+name]=hashlib.sha256(dest.read_bytes()).hexdigest()
    private=runtime/'private';private.mkdir(mode=0o700)
    for name in ['gateway.json','host.json','host.endpoint','controller.pem','controller-key.pem']:
        dest=private/name;shutil.copy2(pairing/name,dest);dest.chmod(0o600)
    subprocess.run([str(interpreter),'-m','venv',str(runtime/'python')],check=True)
    python=runtime/'python/bin/python'
    subprocess.run([str(python),'-m','pip','install','--disable-pip-version-check','websockets==17.2'],check=True,stdout=subprocess.DEVNULL)
    logs=runtime/'logs';logs.mkdir(mode=0o700)
    plist={'Label':'com.polyform.studio.remote','ProgramArguments':[str(python),'-m','controller.remote_websocket_connector',
           '--gateway-config',str(private/'gateway.json'),'--host-config',str(private/'host.json')],
           'WorkingDirectory':str(runtime/'source'),'RunAtLoad':True,
           'KeepAlive':{'SuccessfulExit':False},'ThrottleInterval':30,
           'ProcessType':'Background','StandardOutPath':str(logs/'stdout.log'),'StandardErrorPath':str(logs/'stderr.log'),
           'EnvironmentVariables':{'PYTHONDONTWRITEBYTECODE':'1','PYTHONUNBUFFERED':'1'}}
    (runtime/'com.polyform.studio.remote.plist').write_bytes(plistlib.dumps(plist));(runtime/'com.polyform.studio.remote.plist').chmod(0o600)
    (runtime/'manifest.json').write_text(json.dumps({'schema_version':1,'source_sha256':hashes,'dependency':'websockets==17.2','application_commands':False},indent=2)+'\n')
    (runtime/'manifest.json').chmod(0o400)
    print(json.dumps({'staged':True,'service_started':False,'existing_controller_changed':False}))

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('native','pairing','runtime','interpreter'):p.add_argument('--'+name,type=Path,required=True)
    a=p.parse_args()
    try:stage(a.native,a.pairing,a.runtime,a.interpreter)
    except (OSError,ValueError,subprocess.CalledProcessError):raise SystemExit('remote_runtime_staging_failed') from None
