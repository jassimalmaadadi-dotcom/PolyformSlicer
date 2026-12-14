"""Distinct first-install policy for a native LAN companion, never schema4 migration.

Preparation is local and resumable. Only explicit activate registers new,
exactly owned user LaunchAgents. No credential, printer command or existing
managed installation is read/replaced by this module.
"""
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import ssl
import stat
import subprocess
import sys
import uuid
from xml.parsers.expat import ExpatError

KIND = 'studio_native_lan_installation'
LABEL = 'org.polyform.Studio.Companion.native'
REMOTE_LABEL = 'org.polyform.Studio.Companion.remote'
# Night updates (owner decision Q9: updates install by themselves at night).
UPDATE_LABEL = 'org.polyform.Studio.Companion.update'
# Inline activation on stdin, as the relay enrollment client assembles it.
ACTIVATION_LIMIT = 8192
H264_QUALIFICATION_KEY = 'StudioCameraH264Qualification'
H264_STREAM_CONTRACT_SHA256 = '93e55baeb9289b99d861f8257fa97d190fff722e083ff51841c7780ad2451d6c'
H264_NATIVE_OFFLINE_RECEIPT_SHA256 = 'b9cfadc0253208a22c6d1aec45d0010dac3fe5fc3587b263fecbbd85e533bfa8'


class SetupError(ValueError):
    pass


def require(value, code):
    if not value: raise SetupError(code)


def canonical(value): return json.dumps(value, sort_keys=True, separators=(',', ':'), allow_nan=False).encode()
def digest(data): return hashlib.sha256(data).hexdigest()


def private_dir(path):
    path = Path(path)
    require(path.is_absolute() and path.resolve() == path, 'setup_path_invalid')
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
            'setup_directory_unavailable')
    return path


def read_private(path, maximum=196608):
    path = Path(path)
    require(path.resolve(strict=True) == path, 'setup_file_changed')
    parent = path.parent.lstat()
    require(parent.st_uid == os.geteuid() and stat.S_IMODE(parent.st_mode) == 0o700, 'setup_file_changed')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(fd, 'rb') as source:
        info = os.fstat(source.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1 and
                stat.S_IMODE(info.st_mode) == 0o600 and 0 < info.st_size <= maximum, 'setup_file_changed')
        data = source.read(maximum+1)
        require(len(data) <= maximum, 'setup_file_changed'); return data


def write_once(path, data):
    """Durable no-overwrite claim; exact existing data is resumable."""
    path = Path(path); private_dir(path.parent)
    if path.exists() or path.is_symlink():
        require(read_private(path, max(len(data), 4096)) == data, 'setup_existing_file_changed'); return
    temporary = path.parent / ('.setup-' + str(uuid.uuid4()))
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, 'wb') as output: output.write(data); output.flush(); os.fsync(output.fileno())
        os.link(temporary, path, follow_symlinks=False)
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try: os.fsync(directory)
        finally: os.close(directory)
    finally: temporary.unlink(missing_ok=True)


def qualified_file(path, maximum=2 << 30):
    path = Path(path)
    require(path.resolve(strict=True) == path, 'runtime_symlink_rejected')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(fd, 'rb') as source:
        info = os.fstat(source.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and not info.st_mode & 0o022 and
                info.st_nlink == 1 and 0 <= info.st_size <= maximum, 'runtime_file_unqualified')
        result = hashlib.sha256()
        for block in iter(lambda: source.read(65536), b''): result.update(block)
        return result.hexdigest()


def check_signature(app, team):
    env = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LC_ALL': 'C'}
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)],
                   check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env, timeout=30)
    info = subprocess.run(['/usr/bin/codesign', '-d', '--verbose=4', str(app)], check=True,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=10)
    require(('TeamIdentifier='+team+'\n').encode() in info.stderr and
            b'Identifier=org.polyform.Studio.ControllerPrinterLink\n' in info.stderr, 'runtime_identity_changed')


def camera_h264_qualified(app, manifest_hash):
    """An explicit marker covered by the already verified outer app signature."""
    class UniqueFields(dict):
        def __setitem__(self, key, value):
            require(key not in self, 'runtime_camera_qualification_invalid')
            super().__setitem__(key, value)
    path = app/'Contents/Info.plist'
    info_hash = qualified_file(path, 1 << 20)
    try:
        with path.open('rb') as source: raw = source.read((1 << 20)+1)
        require(digest(raw) == info_hash, 'runtime_camera_qualification_invalid')
        info = plistlib.loads(raw, dict_type=UniqueFields)
    except (ValueError, TypeError, OverflowError, ExpatError, plistlib.InvalidFileException) as error:
        raise SetupError('runtime_camera_qualification_invalid') from error
    require(type(info) is UniqueFields, 'runtime_camera_qualification_invalid')
    if H264_QUALIFICATION_KEY not in info: return False
    marker = info[H264_QUALIFICATION_KEY]
    require(type(marker) is UniqueFields and set(marker) == {'schema_version','stream_contract_sha256',
            'native_offline_receipt_sha256','runtime_manifest_sha256'} and
            type(marker['schema_version']) is int and marker['schema_version'] == 2 and
            marker['stream_contract_sha256'] == H264_STREAM_CONTRACT_SHA256 and
            marker['native_offline_receipt_sha256'] == H264_NATIVE_OFFLINE_RECEIPT_SHA256 and
            marker['runtime_manifest_sha256'] == manifest_hash, 'runtime_camera_qualification_invalid')
    return True


class Runtime:
    def __init__(self, app, signature=check_signature):
        self.app = Path(app).resolve(strict=True)
        self.root = self.app/'Contents/Resources/FreshRuntime'
        raw = (self.root/'manifest.json').read_bytes()
        require(len(raw) <= 1 << 20, 'runtime_manifest_invalid')
        value = json.loads(raw)
        require(set(value) == {'schema_version','kind','team','python','files'} and value['schema_version'] == 1 and
                value['kind'] == 'studio_fresh_runtime' and re.fullmatch(r'[A-Z0-9]{10}', value['team']) and
                type(value['files']) is dict and 1 <= len(value['files']) <= 30000, 'runtime_manifest_invalid')
        signature(self.app, value['team'])
        seen = set()
        for path in self.root.rglob('*'):
            if path.is_dir():
                require(not path.is_symlink(), 'runtime_symlink_rejected'); continue
            relative = str(path.relative_to(self.root))
            if relative == 'manifest.json': continue
            seen.add(relative)
            require(value['files'].get(relative) == qualified_file(path), 'runtime_file_changed')
        require(seen == set(value['files']) and value['python'] in seen and
                'source/controller/server/native_server.py' in seen and
                'source/controller/remote_websocket_connector.py' in seen, 'runtime_incomplete')
        self.python = self.root/value['python']; self.source = self.root/'source'
        self.helper = self.app/'Contents/MacOS/studio-printer-link'
        self.helper_hash = qualified_file(self.helper, 256 << 20)
        self.manifest_hash, self.files = digest(raw), value['files']
        # The signed marker binds code and the final runtime manifest together.
        # Hash the final signed executable, never infer support from its version.
        self.camera_h264_qualified_sha256 = self.helper_hash if camera_h264_qualified(self.app, self.manifest_hash) else None


def printer(value):
    require(type(value) is dict and set(value) == {'name','host','serial'}, 'printer_details_invalid')
    require(type(value['name']) is str and 1 <= len(value['name']) <= 80 and value['name'].strip() == value['name'] and
            not any(ord(c) < 32 for c in value['name']), 'printer_details_invalid')
    host = ipaddress.IPv4Address(value['host'])
    require(str(host) == value['host'] and any(host in ipaddress.ip_network(n) for n in
            ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16')), 'printer_details_invalid')
    require(type(value['serial']) is str and re.fullmatch(r'[A-Z0-9]{10,32}', value['serial']), 'printer_details_invalid')
    return value


def activation(path):
    return activation_value(json.loads(read_private(path, ACTIVATION_LIMIT)))


def activation_value(value):
    """The same rules as a private activation file, for an inline value (§3.2)."""
    require(type(value) is dict and set(value) == {'schema_version','kind','activation_id','proxy_host','app_username','app_secret','host_username','host_secret','remote_protocol'} and
            value['schema_version'] == 2 and value['remote_protocol'] == 3 and value['kind'] == 'studio_remote_activation' and
            type(value['activation_id']) is str and str(uuid.UUID(value['activation_id'])) == value['activation_id'], 'activation_invalid')
    require(type(value['proxy_host']) is str and len(value['proxy_host']) <= 253 and
            re.fullmatch(r'[a-z0-9-]+(?:\.[a-z0-9-]+)+', value['proxy_host']) and
            re.search(r'[a-z]', value['proxy_host'].rsplit('.',1)[1]), 'activation_invalid')
    for role in ('app','host'):
        require(type(value[role+'_username']) is str and type(value[role+'_secret']) is str and
                re.fullmatch(r'[a-z0-9-]{16,64}', value[role+'_username']) and
                re.fullmatch(r'[0-9a-f]{64}', value[role+'_secret']), 'activation_invalid')
    require(value['app_username'] != value['host_username'] and value['app_secret'] != value['host_secret'], 'activation_invalid')
    return value


def legacy_paths(home):
    home=Path(home)
    return (home/'Library/Application Support/Polyform Studio Controller',
            home/'Library/LaunchAgents/com.polyform.studio.controller.plist')


def reject_legacy(paths):
    # Presence only. Do not inspect, unlock, open or rewrite an older ledger.
    require(not any(Path(path).exists() or Path(path).is_symlink() for path in paths),'existing_managed_installation')


def create_tls(private, hostname):
    cert, key = private/'controller.pem', private/'controller-key.pem'
    if cert.exists() and key.exists():
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain(cert, key)
        return read_private(cert, 16384)
    # Retain the generated pair privately until BOTH final names are durable.
    # A retry may finish publication; it never replaces a prior key or pin.
    pending = private/'tls-preparing'
    require((not cert.exists() and not key.exists()) or pending.is_dir(), 'tls_setup_incomplete')
    private_dir(pending)
    temporary_cert, temporary_key = pending/'controller.pem', pending/'controller-key.pem'
    configuration = ('[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN='+hostname+
                     '\n[ext]\nsubjectAltName=DNS:'+hostname+',IP:127.0.0.1\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n').encode()
    write_once(pending/'tls-request.cnf', configuration)
    env = {'PATH':'/usr/bin:/bin:/usr/sbin:/sbin','LC_ALL':'C'}
    if not temporary_cert.exists():
        options = ['-key',str(temporary_key)] if temporary_key.exists() else ['-newkey','rsa:3072','-nodes','-keyout',str(temporary_key)]
        if temporary_key.exists(): read_private(temporary_key,16384)
        old = os.umask(0o077)
        try:
            subprocess.run(['/usr/bin/openssl','req','-x509','-sha256','-days','825',*options,
                '-config',str(pending/'tls-request.cnf'),'-out',str(temporary_cert)], check=True,
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env, timeout=45)
        finally: os.umask(old)
    certificate, secret = read_private(temporary_cert,16384), read_private(temporary_key,16384)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain(temporary_cert, temporary_key)
    write_once(key, secret); write_once(cert, certificate)
    return certificate



def service_definitions(root, helper, source):
    """The LaunchAgent definitions of an installation: nothing else decides them.

    The two services (controller, relay) and the night update agent. The update
    agent runs only at night, never at load, and checks the official feed
    from the installed runtime; `fresh_update` adds it to an older install
    once, as a tested definitions migration (§7.3, review relay #14).
    """
    root=Path(root);private=root/'private'
    base={'RunAtLoad':True,'KeepAlive':{'SuccessfulExit':False},'ThrottleInterval':30,'ProcessType':'Background',
          'WorkingDirectory':str(source),'EnvironmentVariables':{'PYTHONDONTWRITEBYTECODE':'1','PYTHONNOUSERSITE':'1','PYTHONUNBUFFERED':'1','PATH':'/usr/bin:/bin:/usr/sbin:/sbin'}}
    # launchd starts the app's own executable, which starts the bundled Python service
    # (controller.server.native_server) and stays its parent. Started directly, macOS counts
    # the service's local-network use as "python3", which has no permission and gets no
    # prompt; this way it belongs to the app the user allowed.
    service=lambda role:[str(helper),'--companion-service',role,'--manifest',str(private/'installation.json')]
    return {LABEL:{**base,'Label':LABEL,'ProgramArguments':service('controller'),
                   'StandardOutPath':str(root/'logs/controller.stdout'),'StandardErrorPath':str(root/'logs/controller.stderr')},
            REMOTE_LABEL:{**base,'Label':REMOTE_LABEL,'ProgramArguments':service('relay'),
                   'StandardOutPath':str(root/'logs/remote.stdout'),'StandardErrorPath':str(root/'logs/remote.stderr')},
            UPDATE_LABEL:update_definition(root, helper, source)}


def update_definition(root, helper, source):
    """The night update agent: 03:30 local time, no start at load, no restart on exit."""
    root=Path(root);private=root/'private'
    return {'Label':UPDATE_LABEL,'ProgramArguments':[str(helper),'--companion-update','--manifest',str(private/'installation.json')],
            'StartCalendarInterval':{'Hour':3,'Minute':30},'RunAtLoad':False,'ProcessType':'Background','LowPriorityIO':True,
            'WorkingDirectory':str(source),
            'EnvironmentVariables':{'PYTHONDONTWRITEBYTECODE':'1','PYTHONNOUSERSITE':'1','PYTHONUNBUFFERED':'1','PATH':'/usr/bin:/bin:/usr/sbin:/sbin'},
            'StandardOutPath':str(root/'logs/update.stdout'),'StandardErrorPath':str(root/'logs/update.stderr')}


def valid_controller_config(config):
    require(type(config) is dict and set(config)=={'api_version','controller_id','bearer_token'} and config['api_version']==1 and
            type(config['controller_id']) is str and str(uuid.UUID(config['controller_id']))==config['controller_id'] and
            type(config['bearer_token']) is str and re.fullmatch(r'[A-Za-z0-9_-]{43}',config['bearer_token']), 'setup_identity_changed')
    return config


def begin_pairing_history(private, gateway_secret):
    from .further_printers import FileStore, NAME
    from .remote_access import direct_tag_key
    return FileStore(private/NAME, direct_tag_key(gateway_secret)).begin_pairing_history()


def gateway_targets(host): return ['127.0.0.1:9443',host+':8883',host+':322']
def host_record(remote): return {'schema_version':1,'username':remote['host_username'],'secret':remote['host_secret'],'targets':['127.0.0.1:1']}
def host_endpoint(remote): return ('wss://'+remote['proxy_host']+'/studio/v3/host\n').encode()


# Records a printer switch may rewrite besides the seals (installation.json) and the descriptor.
RETARGET_RECORDS = ('setup-intent.json','worker.json','remote.json','gateway.json','controller.json')
# What prepare-printer writes before installation.json. Without installation.json no service
# ever ran from them and no iPad holds them, so a first pairing that changed its inputs may
# drop them (§3.2, review relay #1): nobody has to delete folders by hand.
PRINTER_STAGE = ('setup-intent.json','worker.json','remote.json','gateway.json','host.json','host.endpoint','Studio Companion Setup.json')


def replace_private(path, data):
    """Atomic private replace inside a 0700 folder (reset-activation only)."""
    path = Path(path); private_dir(path.parent)
    if path.exists() or path.is_symlink(): read_private(path, max(len(data), 1 << 16))
    temporary = path.parent / ('.setup-' + str(uuid.uuid4()))
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, 'wb') as output: output.write(data); output.flush(); os.fsync(output.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try: os.fsync(directory)
        finally: os.close(directory)
    finally: temporary.unlink(missing_ok=True)


class FreshInstaller:
    """First install in two halves (§3.2): an identity that needs no printer, then the printer.

    `prepare_identity` runs when the window opens (it gives the certificate pin the
    iPad checks). `prepare_printer` runs once an iPad handed over its printer and
    the access code is already in the Keychain. `prepare` (today's single request)
    is both, with byte-identical results.
    """
    def __init__(self, root, runtime, *, tls=create_tls, legacy=(), new_uuid=uuid.uuid4,
                 token_urlsafe=secrets.token_urlsafe, token_hex=secrets.token_hex):
        self.root, self.runtime, self.tls, self.legacy = Path(root), runtime, tls, tuple(legacy)
        self.new_uuid, self.token_urlsafe, self.token_hex = new_uuid, token_urlsafe, token_hex

    @property
    def private(self): return self.root/'private'

    def _hostname(self, value):
        require(type(value) is str and re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.local',value), 'mac_name_invalid')
        return value

    def _identity_config(self):
        identity_path = self.private/'controller.json'
        if identity_path.exists(): config = json.loads(read_private(identity_path,4096))
        else:
            config = {'api_version':1,'controller_id':str(self.new_uuid()),'bearer_token':self.token_urlsafe(32)}
            write_once(identity_path,canonical(config))
        valid_controller_config(config)
        return config

    def _activation_request(self, request):
        """Inline activation, an activation file (tests, old callers), or the stored one."""
        stored = self.private/'activation.json'
        if request.get('activation') is not None:
            require('activation_path' not in request, 'setup_request_invalid')
            return activation_value(request['activation'])
        if 'activation_path' in request: return activation(Path(request['activation_path']))
        require(stored.exists(), 'activation_required')
        return activation(stored)

    def _installed_present(self):
        path = self.private/'installation.json'
        return path.exists() or path.is_symlink()

    def _drop_printer_stage(self):
        """Before the first pairing finished only: remove printer-stage records (see PRINTER_STAGE)."""
        require(not self._installed_present(), 'already_installed')
        for name in PRINTER_STAGE:
            path = self.private/name
            if path.exists() or path.is_symlink():
                require(path.is_file() and not path.is_symlink(), 'setup_file_changed'); path.unlink()

    def _drop_tls(self):
        """Before the first pairing finished only: the pair named an old host name; a new one follows."""
        require(not self._installed_present(), 'already_installed')
        for name in ('controller.pem','controller-key.pem'):
            path = self.private/name
            if path.exists() or path.is_symlink():
                require(path.is_file() and not path.is_symlink(), 'setup_file_changed'); path.unlink()
        pending = self.private/'tls-preparing'
        if pending.is_symlink(): raise SetupError('setup_file_changed')
        if pending.exists(): shutil.rmtree(pending)

    def _replace_identity_intent(self, path, intent, hostname):
        """macOS renamed the Mac (it adds "-2" by itself on a Bonjour name clash) or the app moved,
        before the first pairing finished (review relay #1). The route cannot change here: the
        caller already matched activation.json byte for byte, so differing activation fields can
        only be a reset-activation that stopped between its two writes. The old TLS pair named
        the old host name, so it is made again first, then the intent is replaced: a crash in
        between repeats this on the next try."""
        saved = json.loads(read_private(path, 4096))
        require(type(saved) is dict and set(saved) == set(intent) and saved['schema_version'] == 1, 'setup_existing_file_changed')
        self._drop_printer_stage()
        if saved['hostname'] != hostname:
            self._drop_tls(); self.tls(self.private, hostname)
        replace_private(path, canonical(intent))

    def prepare_identity(self, request):
        reject_legacy(self.legacy)
        require(type(request) is dict and set(request) in ({'hostname','activation'},{'hostname','activation_path'},{'hostname'}),
                'setup_request_invalid')
        hostname = self._hostname(request['hostname'])
        remote = self._activation_request(request)
        private_dir(self.root)
        private = private_dir(self.private); private_dir(self.root/'state'); private_dir(self.root/'logs')
        write_once(private/'activation.json', canonical(remote))
        intent = {'schema_version':1,'hostname':hostname,'activation_id':remote['activation_id'],
                  'activation_sha256':digest(canonical(remote)),'app':str(self.runtime.app)}
        intent_path = private/'identity-intent.json'
        if (intent_path.exists() and not self._installed_present() and
                read_private(intent_path, max(len(canonical(intent)), 4096)) != canonical(intent)):
            self._replace_identity_intent(intent_path, intent, hostname)
        else:
            # Once installed, the identity is sealed and never changes here (R3).
            write_once(intent_path, canonical(intent))
        self._identity_config()
        certificate = self.tls(private,hostname)
        pin = digest(ssl.PEM_cert_to_DER_cert(certificate.decode('ascii')))
        return {'identity':True,'certificate_sha256':pin,'printer_actions':0,'credentials_read':False}

    def _identity(self):
        private = self.private
        for name in ('identity-intent.json','activation.json','controller.json','controller.pem','controller-key.pem'):
            require((private/name).exists(), 'identity_required')
        intent = json.loads(read_private(private/'identity-intent.json',4096))
        require(type(intent) is dict and set(intent)=={'schema_version','hostname','activation_id','activation_sha256','app'} and
                intent['schema_version']==1 and intent['app']==str(self.runtime.app), 'setup_identity_changed')
        remote = activation(private/'activation.json')
        require(intent['activation_id']==remote['activation_id'] and intent['activation_sha256']==digest(canonical(remote)),
                'setup_identity_changed')
        return intent, remote

    def prepare_printer(self, request):
        reject_legacy(self.legacy)
        require(type(request) is dict and set(request) == {'printer'}, 'setup_request_invalid')
        selected = printer(request['printer'])
        identity, remote = self._identity()
        return self._prepare_printer(selected, identity['hostname'], remote)

    def prepare(self, request):
        reject_legacy(self.legacy)
        require(type(request) is dict and set(request) == {'printer','hostname','activation_path'}, 'setup_request_invalid')
        printer(request['printer'])
        self.prepare_identity({'hostname':request['hostname'],'activation_path':request['activation_path']})
        return self.prepare_printer({'printer':request['printer']})

    def _prepare_printer(self, selected, hostname, remote):
        private = self.private
        intent = {'schema_version':1,'printer':selected,'hostname':hostname,'activation_id':remote['activation_id'],
                  'activation_sha256':digest(canonical(remote)),'app':str(self.runtime.app),'runtime_sha256':self.runtime.manifest_hash}
        staged = private/'setup-intent.json'
        if (staged.exists() and not self._installed_present() and
                read_private(staged, max(len(canonical(intent)), 4096)) != canonical(intent)):
            # An interrupted first pairing for another printer or address (the router moved it).
            self._drop_printer_stage()
        write_once(staged,canonical(intent))
        config = self._identity_config()
        certificate = self.tls(private,hostname)
        der = ssl.PEM_cert_to_DER_cert(certificate.decode('ascii')); pin=digest(der)
        address='https://'+hostname+':9443'
        worker={'expectedPrinterSerial':selected['serial'],'reports':{'enabled':True,'host':selected['host']},
                'lan_print':{'enabled':True,'executable':str(self.runtime.helper),'executable_sha256':self.runtime.helper_hash,'root':str(self.runtime.app)}}
        qualification = getattr(self.runtime, 'camera_h264_qualified_sha256', None)
        if qualification is not None:
            require(type(qualification) is str and re.fullmatch(r'[0-9a-f]{64}', qualification) and
                    qualification == self.runtime.helper_hash, 'runtime_camera_qualification_invalid')
            worker['camera_h264_qualified_sha256'] = qualification
        write_once(private/'worker.json',canonical(worker))
        if (private/'remote.json').exists():
            saved = json.loads(read_private(private/'remote.json',16384))
            require(saved.get('schema_version')==3, 'remote_pairing_upgrade_required')
            mac_user, mac_secret = saved.get('username'), saved.get('secret')
            require(isinstance(mac_user,str) and re.fullmatch(r'[a-z0-9-]{16,64}',mac_user) and
                    isinstance(mac_secret,str) and re.fullmatch(r'[0-9a-f]{64}',mac_secret) and
                    mac_secret not in (remote['app_secret'],remote['host_secret']), 'gateway_identity_invalid')
        else:
            mac_user, mac_secret = 'studio-mac-' + self.token_hex(12), self.token_hex(32)
            begin_pairing_history(private, mac_secret)
        pairing={'schema_version':3,'proxy_host':remote['proxy_host'],'proxy_port':443,'username':mac_user,
                 'secret':mac_secret,'relay_username':remote['app_username'],'relay_secret':remote['app_secret'],
                 'gateway_certificate_pem':certificate.decode('ascii'),'controller_address':address,'controller_certificate_sha256':pin,
                 'printer_host':selected['host'],'printer_serial_sha256':digest(selected['serial'].encode())}
        write_once(private/'remote.json',canonical(pairing))
        gateway={'schema_version':2,'username':mac_user,'secret':mac_secret,
                 'targets':gateway_targets(selected['host']),'aliases':{hostname+':9443':'127.0.0.1:9443'}}
        write_once(private/'gateway.json',canonical(gateway))
        write_once(private/'host.json',canonical(host_record(remote)))
        write_once(private/'host.endpoint',host_endpoint(remote))
        paths=self.record_paths()
        seals={str(p):{'sha256':digest(read_private(p)), 'private':True} for p in paths.values()}
        seals[str(self.runtime.helper)]={'sha256':self.runtime.helper_hash,'private':False}
        manifest={'schema_version':1,'kind':KIND,'controller_id':config['controller_id'],'certificate_pin':pin,
                  'tls_host':hostname,'bind':'0.0.0.0','port':9443,'app':str(self.runtime.app),'runtime_sha256':self.runtime.manifest_hash,
                  'state':str(self.root/'state'),'files':seals,**{k:str(v) for k,v in paths.items()}}
        write_once(private/'installation.json',canonical(manifest))
        write_once(private/'Studio Companion Setup.json',canonical(self.context(selected, address, config['controller_id'], pin)))
        for name in ('controller.stdout','controller.stderr','remote.stdout','remote.stderr','update.stdout','update.stderr'):
            path=self.root/'logs'/name
            if not path.exists(): write_once(path,b'')
        return {'prepared':True,'activated':False,'context':str(private/'Studio Companion Setup.json'),
                'manifest_sha256':digest(canonical(manifest)),'printer_actions':0,'credentials_read':False}

    def record_paths(self):
        private = self.private
        return {'config':private/'controller.json','worker_config':private/'worker.json','cert':private/'controller.pem','key':private/'controller-key.pem',
                'gateway':private/'gateway.json','host':private/'host.json','endpoint':private/'host.endpoint','remote':private/'remote.json'}

    def context(self, selected, address, controller_id, pin, contents=None):
        """The setup descriptor; `contents` gives the bytes of records about to be written."""
        private = self.private; contents = contents or {}
        sources={'manifest':private/'installation.json','config':private/'controller.json','worker':private/'worker.json',
                 'certificate':private/'controller.pem','remote':private/'remote.json'}
        def sealed(path): return contents[str(path)] if str(path) in contents else read_private(path)
        return {'schema_version':1,'kind':'studio_companion_setup_context','printer':selected,'controller_address':address,
                'controller_id':controller_id,'certificate_sha256':pin,
                **{k:{'path':str(v),'sha256':digest(sealed(v))} for k,v in sources.items()},
                'helper':{'path':str(self.runtime.helper),'sha256':self.runtime.helper_hash}}

    def reset_activation(self, request):
        """Replace the route before the first pairing only (§3.4, §4.7): the old route is gone."""
        reject_legacy(self.legacy)
        require(type(request) is dict and set(request) == {'activation'}, 'setup_request_invalid')
        private = self.private
        require(not self._installed_present(), 'already_installed')
        require((private/'activation.json').exists(), 'identity_required')
        remote = activation_value(request['activation'])
        # prepare-identity writes activation.json first; if it stopped before the intent,
        # there is no intent to carry over and the next prepare-identity writes it (review relay #1).
        intent_path = private/'identity-intent.json'
        intent = None
        if intent_path.exists() or intent_path.is_symlink():
            intent = json.loads(read_private(intent_path,4096))
            require(type(intent) is dict and intent.get('app')==str(self.runtime.app), 'setup_identity_changed')
            intent = {**intent,'activation_id':remote['activation_id'],'activation_sha256':digest(canonical(remote))}
        # Printer-stage records written before an interrupted first pairing hold the old route.
        self._drop_printer_stage()
        replace_private(private/'activation.json', canonical(remote))
        if intent is not None: replace_private(intent_path, canonical(intent))
        return {'reset':True,'printer_actions':0,'credentials_read':False}

    def retarget(self, request, transaction, *, build):
        with transaction.exclusive():
            return self._retarget(request, transaction, build=build)

    def _retarget(self, request, transaction, *, build):
        """Point the installed Mac at another printer, or another address (§3.5).

        With `rotate` (every printer switch, and "Sign Out All iPads", §3.10) the
        controller token and the gateway secret are new; nothing else changes.
        """
        reject_legacy(self.legacy)
        require(type(request) is dict and set(request) in ({'printer'},{'printer','rotate'}) and
                type(request.get('rotate',False)) is bool, 'setup_request_invalid')
        selected = printer(request['printer']); rotate = request.get('rotate', False)
        manifest = self.installed(transaction)
        private = self.private
        before = {name: read_private(private/name) for name in RETARGET_RECORDS}
        intent = json.loads(before['setup-intent.json']); worker = json.loads(before['worker.json'])
        remote = json.loads(before['remote.json']); gateway = json.loads(before['gateway.json'])
        config = json.loads(before['controller.json'])
        if selected['serial'] != worker['expectedPrinterSerial']:
            from .server.printer_recovery import promotion_blocked
            require(not promotion_blocked(self.root/'state', digest(selected['serial'].encode())),
                    'printer_recovery_required')
        intent['printer'] = selected
        worker['expectedPrinterSerial'] = selected['serial']; worker['reports'] = {**worker['reports'],'host':selected['host']}
        remote['printer_host'] = selected['host']; remote['printer_serial_sha256'] = digest(selected['serial'].encode())
        gateway['targets'] = gateway_targets(selected['host'])
        history_marker = None
        if rotate:
            config['bearer_token'] = self.token_urlsafe(32); valid_controller_config(config)
            secret = self.token_hex(32)
            require(secret != remote['secret'] and secret != remote['relay_secret'], 'gateway_identity_invalid')
            history_marker = begin_pairing_history(private, secret)
            remote['secret'] = secret; gateway['secret'] = secret
        after = {'setup-intent.json':canonical(intent),'worker.json':canonical(worker),'remote.json':canonical(remote),
                 'gateway.json':canonical(gateway),'controller.json':canonical(config)}
        try:
            result = self._commit(manifest, before, after, transaction, operation='retarget', build=build, printer_value=selected)
        except BaseException:
            if history_marker is not None:
                history_marker.unlink(missing_ok=True)
            raise
        return {'retargeted':True,'rotated':rotate,'changed':result,'printer_actions':0,'credentials_read':False}

    def reroute(self, request, transaction, *, build):
        with transaction.exclusive():
            return self._reroute(request, transaction, build=build)

    def _reroute(self, request, transaction, *, build):
        """Move an installed Mac to a new relay route after the old one is gone (410, §4.7)."""
        reject_legacy(self.legacy)
        require(type(request) is dict and set(request) == {'activation'}, 'setup_request_invalid')
        remote_activation = activation_value(request['activation'])
        manifest = self.installed(transaction)
        private = self.private
        require((private/'activation.json').exists() and (private/'identity-intent.json').exists(), 'reroute_requires_enrolled_route')
        names = RETARGET_RECORDS + ('activation.json','identity-intent.json','host.json','host.endpoint')
        before = {name: read_private(private/name) for name in names}
        old = activation_value(json.loads(before['activation.json']))
        require(old['activation_id'] != remote_activation['activation_id'], 'route_unchanged')
        intent = json.loads(before['setup-intent.json']); identity = json.loads(before['identity-intent.json'])
        remote = json.loads(before['remote.json'])
        for record in (intent, identity):
            record['activation_id'] = remote_activation['activation_id']
            record['activation_sha256'] = digest(canonical(remote_activation))
        remote['proxy_host'] = remote_activation['proxy_host']
        remote['relay_username'] = remote_activation['app_username']; remote['relay_secret'] = remote_activation['app_secret']
        require(remote['secret'] not in (remote_activation['app_secret'], remote_activation['host_secret']), 'gateway_identity_invalid')
        after = {'activation.json':canonical(remote_activation),'identity-intent.json':canonical(identity),
                 'setup-intent.json':canonical(intent),'remote.json':canonical(remote),
                 'host.json':canonical(host_record(remote_activation)),'host.endpoint':host_endpoint(remote_activation)}
        printer_value = intent['printer']
        result = self._commit(manifest, before, after, transaction, operation='reroute', build=build, printer_value=printer_value)
        return {'rerouted':True,'changed':result,'printer_actions':0,'credentials_read':False}

    def installed(self, transaction):
        """The checks of `fresh_update inspect`: every seal intact, the agents exact, no open journal."""
        transaction.require_closed()
        private = self.private
        manifest = json.loads(read_private(private/'installation.json'))
        require(type(manifest) is dict and manifest.get('kind') == KIND and manifest.get('schema_version') == 1, 'fresh_installation_required')
        require(manifest['app'] == str(self.runtime.app) and manifest['runtime_sha256'] == self.runtime.manifest_hash, 'runtime_file_changed')
        for path, seal in manifest['files'].items():
            observed = digest(read_private(path)) if seal['private'] else qualified_file(path)
            require(observed == seal['sha256'], 'installation_file_changed')
        definitions = service_definitions(self.root, self.runtime.helper, self.runtime.source)
        for label in (LABEL, REMOTE_LABEL):
            require(FreshInstaller._agent_bytes(transaction.launch_agents/(label + '.plist')) ==
                    plistlib.dumps(definitions[label], sort_keys=True), 'service_definition_changed')
        context = json.loads(read_private(private/'Studio Companion Setup.json'))
        require(context['manifest'] == {'path': str(private/'installation.json'), 'sha256': digest(read_private(private/'installation.json'))},
                'native_context_changed')
        return manifest

    def _commit(self, manifest, before, after, transaction, *, operation, build, printer_value):
        from .fresh_transaction import health_probes
        private = self.private
        after = {name: raw for name, raw in after.items() if raw != before[name]}
        manifest_after = json.loads(canonical(manifest))
        paths = {str(private/name): raw for name, raw in after.items()}
        for path in paths:
            if path in manifest_after['files']: manifest_after['files'][path] = {'sha256': digest(paths[path]), 'private': True}
        if 'controller.json' in after:
            require(json.loads(after['controller.json'])['controller_id'] == manifest['controller_id'], 'setup_identity_changed')
        manifest_raw = canonical(manifest_after)
        paths[str(private/'installation.json')] = manifest_raw
        address = 'https://' + manifest['tls_host'] + ':' + str(manifest['port'])
        context = self.context(printer_value, address, manifest['controller_id'], manifest['certificate_pin'], contents=paths)
        paths[str(private/'Studio Companion Setup.json')] = canonical(context)
        records = {}
        for path, raw in paths.items():
            old = read_private(path)
            if old != raw: records[path] = {'before': old.hex(), 'after': raw.hex()}
        if not records: return 0
        probes = health_probes(manifest, private, connector_must_be_ready=False)
        journal = {'schema_version': 1, 'operation': operation, 'app': manifest['app'], 'records': records,
                   'health': probes, 'previous_build': build, 'candidate_build': build}
        if operation == 'retarget' and json.loads(before['worker.json'])['expectedPrinterSerial'] != printer_value['serial']:
            # The first check can race an incoming mobile request. Check again
            # after both old services stopped, before replacing any record.
            from .server.printer_recovery import promotion_blocked
            def check_target(_):
                require(not promotion_blocked(self.root/'state', digest(printer_value['serial'].encode())),
                        'printer_recovery_required')
            transaction.run(journal, switch=check_target)
        else:
            transaction.run(journal)
        return len(records)

    def launch_plists(self):
        reject_legacy(self.legacy)
        private=self.root/'private'; manifest=json.loads(read_private(private/'installation.json'))
        require(manifest['kind']==KIND and manifest['runtime_sha256']==self.runtime.manifest_hash and manifest['app']==str(self.runtime.app),'runtime_file_changed')
        for path,seal in manifest['files'].items():
            current=digest(read_private(path)) if seal['private'] else qualified_file(path)
            require(current==seal['sha256'],'setup_file_changed')
        return service_definitions(self.root,self.runtime.helper,self.runtime.source)

    @staticmethod
    def _agent_bytes(path):
        fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_CLOEXEC)
        with os.fdopen(fd,'rb') as stream:
            info=os.fstat(stream.fileno())
            require(stat.S_ISREG(info.st_mode) and info.st_uid==os.geteuid() and info.st_nlink==1 and
                    stat.S_IMODE(info.st_mode)==0o600 and 0<info.st_size<=65536,'launch_definition_changed')
            return stream.read(65537)

    @staticmethod
    def _loaded(label, path, definition, runner):
        result=runner(['/bin/launchctl','print','gui/'+str(os.getuid())+'/'+label],check=False,
                      stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=10,
                      env={'PATH':'/usr/bin:/bin:/usr/sbin:/sbin','LC_ALL':'C'})
        if result.returncode!=0:
            require(result.returncode==113 and ('Could not find service "'+label+'"').encode() in result.stderr,
                    'launch_state_unknown')
            return False
        text=result.stdout.decode('utf-8','strict')
        arguments=re.search(r'(?m)^\s*arguments = \{\n(.*?)^\s*\}',text,re.S)
        require(arguments is not None and [line.strip() for line in arguments.group(1).splitlines() if line.strip()]==definition['ProgramArguments'] and
                ('path = '+str(path)+'\n') in text and ('program = '+definition['ProgramArguments'][0]+'\n') in text,
                'launch_identity_changed')
        return True

    def activate(self, launch_agents, runner=subprocess.run):
        # User-click only. Never bootout, replace or unload another service.
        plists=self.launch_plists(); launch_agents=Path(launch_agents)
        if not launch_agents.exists():
            require(launch_agents.parent.resolve(strict=True)==launch_agents.parent and launch_agents.parent.is_dir(),'launch_directory_unavailable')
            launch_agents.mkdir(mode=0o755)
        require(launch_agents.is_dir() and launch_agents.resolve()==launch_agents,'launch_directory_unavailable')
        info=launch_agents.stat();require(info.st_uid==os.geteuid() and not info.st_mode & 0o022,'launch_directory_unavailable')
        encoded={label:plistlib.dumps(value,sort_keys=True) for label,value in plists.items()}
        plan=self.root/'private/activation-plan.json'
        expected=canonical({'schema_version':1,'definitions':{label:digest(raw) for label,raw in encoded.items()}})
        if not plan.exists():
            for label,definition in plists.items():
                path=launch_agents/(label+'.plist')
                require(not path.exists() and not path.is_symlink(),'companion_already_registered')
                require(not self._loaded(label,path,definition,runner),'companion_already_registered')
        write_once(plan,expected)
        for label,value in plists.items():
            target=launch_agents/(label+'.plist');data=encoded[label]
            if target.exists() or target.is_symlink():
                require(self._agent_bytes(target)==data,'launch_definition_changed')
            else:
                fd=os.open(target,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW|os.O_CLOEXEC,0o600)
                with os.fdopen(fd,'wb') as stream:stream.write(data);stream.flush();os.fsync(stream.fileno())
        started=[]
        for label,definition in plists.items():
            target=launch_agents/(label+'.plist')
            if self._loaded(label,target,definition,runner):started.append(label);continue
            try:
                runner(['/bin/launchctl','bootstrap','gui/'+str(os.getuid()),str(target)],
                       check=True,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=30,
                       env={'PATH':'/usr/bin:/bin:/usr/sbin:/sbin','LC_ALL':'C'})
            except (OSError,subprocess.SubprocessError):
                # Resolve only through the exact read-only loaded definition;
                # never blindly repeat an activation with a lost outcome.
                if not self._loaded(label,target,definition,runner):
                    return {'activated':False,'needs_attention':True,'registered_count':len(started),'printer_actions':0}
            require(self._loaded(label,target,definition,runner),'launch_state_unknown');started.append(label)
        return {'activated':True,'needs_attention':False,'registered_count':len(started),'printer_actions':0}


ACTIONS = ('prepare','prepare-identity','prepare-printer','activate','retarget','reset-activation','reroute')
# Codes the window may show a distinct line for. They name no path, value or secret.
REPORTED_ERRORS = frozenset({'existing_managed_installation','already_installed','recovery_required','transaction_busy','identity_required',
                             'activation_required','activation_invalid','printer_details_invalid','mac_name_invalid',
                             'setup_identity_changed','installation_file_changed','service_definition_changed',
                             'retarget_failed_previous_restored','reroute_failed_previous_restored','route_unchanged',
                             'reroute_requires_enrolled_route','fresh_installation_required','runtime_file_changed'})


def request_from(stream, limit=16384):
    raw=stream.read(limit+1);require(len(raw)<=limit,'setup_request_invalid')
    return json.loads(raw)


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--app',type=Path,required=True);parser.add_argument('--action',choices=ACTIONS,required=True)
    args=parser.parse_args()
    try:
        # The window sends printer metadata, a hostname and the relay activation;
        # never an access code. Python never reads the Keychain.
        import pwd
        home=Path(pwd.getpwuid(os.getuid()).pw_dir)
        runtime=Runtime(args.app)
        installer=FreshInstaller(home/'Library/Application Support/Polyform Studio Companion',runtime,legacy=legacy_paths(home))
        if args.action=='activate': result=installer.activate(home/'Library/LaunchAgents')
        elif args.action in ('retarget','reroute'):
            from .companion_identity import identity
            from .fresh_transaction import FreshServices, Transaction
            transaction=Transaction(installer.private,home/'Library/LaunchAgents',FreshServices())
            build=identity(runtime.source/'controller/companion-build.json')['build_id']
            request=request_from(sys.stdin.buffer, ACTIVATION_LIMIT if args.action=='reroute' else 16384)
            result=(installer.retarget if args.action=='retarget' else installer.reroute)(request,transaction,build=build)
        else:
            request=request_from(sys.stdin.buffer)
            result={'prepare':installer.prepare,'prepare-identity':installer.prepare_identity,'prepare-printer':installer.prepare_printer,
                    'reset-activation':installer.reset_activation}[args.action](request)
        print(json.dumps(result,sort_keys=True));return 0
    except SetupError as error:
        code=str(error) if str(error) in REPORTED_ERRORS else 'setup_incomplete'
        print(json.dumps({'prepared':False,'activated':False,'needs_attention':True,'error':code,'printer_actions':0}));return 1
    except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError):
        print(json.dumps({'prepared':False,'activated':False,'needs_attention':True,'error':'setup_incomplete','printer_actions':0}));return 1

if __name__=='__main__':raise SystemExit(main())
