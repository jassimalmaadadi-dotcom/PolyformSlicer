"""Prepare private single-owner relay files without deployment or installation.

Reads only the existing controller manifest and printer identity. Printer access
codes and controller bearer tokens are never copied into remote pairing files.
"""
import argparse
import base64
import hashlib
import ipaddress
import json
import os
import plistlib
import subprocess
from pathlib import Path
import re
import secrets
import ssl
from controller.lifecycle import read_file
from urllib.parse import urlsplit


def write_private(path, value):
    raw = value if isinstance(value, bytes) else (json.dumps(value, indent=2)+'\n').encode()
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as stream: stream.write(raw)


def _encrypted_destination(output):
    """Fail closed before staging credentials on an unencrypted volume."""
    try:
        parent = output.parent.resolve(strict=True)
        rows = subprocess.check_output(['/bin/df', '-P', str(parent)], text=True, timeout=10).splitlines()
        device = rows[-1].split()[0]
        if not device.startswith('/dev/'):
            return False
        info = plistlib.loads(subprocess.check_output(
            ['/usr/sbin/diskutil', 'info', '-plist', device], timeout=10))
        if not isinstance(info, dict):
            return False
        return info.get('Encryption') is True and (
            info.get('EncryptionThisVolumeProper') is True or info.get('FileVault') is True)
    except (OSError, ValueError, IndexError, subprocess.SubprocessError, plistlib.InvalidFileException):
        return False


def prepare(manifest_path, printer_path, hostname, output):
    if not re.fullmatch(r'[a-z0-9-]+\.[a-z0-9-]+\.workers\.dev', hostname):
        raise ValueError('invalid_host')
    if output.exists(): raise ValueError('output_already_exists')
    if not _encrypted_destination(output): raise ValueError('unencrypted_output_volume')
    output.mkdir(mode=0o700, parents=False)
    manifest = json.loads(manifest_path.read_bytes())
    worker = json.loads(Path(manifest['worker_config']).read_bytes())
    printer = json.loads(printer_path.read_bytes())
    if printer['serial'] != worker['expectedPrinterSerial']: raise ValueError('printer_identity_mismatch')
    address = 'https://' + manifest['tls_host'] + ':' + str(manifest['port'])
    origin = urlsplit(address)
    controller_ip = manifest['bind']
    if controller_ip in ('0.0.0.0', '::'):
        # Listening on every address: an IPv4 TLS host is itself a valid target.
        # Only *.local names may be aliases (remote_access.load_config), so an
        # IP-to-loopback alias would make the gateway config fail to load.
        try: controller_ip = str(ipaddress.IPv4Address(origin.hostname))
        except ValueError: controller_ip = '127.0.0.1'
    for host in (controller_ip, printer['host']):
        if not ipaddress.IPv4Address(host).is_private: raise ValueError('invalid_private_target')
    app_user = 'studio-app-' + secrets.token_hex(12)
    host_user = 'studio-host-' + secrets.token_hex(12)
    app_secret, host_secret = secrets.token_hex(32), secrets.token_hex(32)
    mac_user, mac_secret = 'studio-mac-' + secrets.token_hex(12), secrets.token_hex(32)
    certificate = read_file(Path(manifest['cert']), private=True, maximum=16384)
    if hashlib.sha256(ssl.PEM_cert_to_DER_cert(certificate.decode('ascii'))).hexdigest() != manifest['certificate_pin']:
        raise ValueError('gateway_certificate_mismatch')
    authorization = lambda u, s: 'Basic ' + base64.b64encode((u+':'+s).encode()).decode()
    gateway = {'schema_version':2, 'username':mac_user, 'secret':mac_secret,
               'targets':[f'{controller_ip}:{origin.port}',printer['host']+':8883',printer['host']+':322'],
               'aliases':{f'{origin.hostname}:{origin.port}':f'{controller_ip}:{origin.port}'} if origin.hostname != controller_ip else {}}
    host = {'schema_version':1, 'username':host_user, 'secret':host_secret, 'targets':['127.0.0.1:1']}
    pairing = {'schema_version':3, 'proxy_host':hostname, 'proxy_port':443,
               'username':mac_user, 'secret':mac_secret, 'relay_username':app_user, 'relay_secret':app_secret,
               'gateway_certificate_pem':certificate.decode('ascii'), 'controller_address':address,
               'controller_certificate_sha256':manifest['certificate_pin'], 'printer_host':printer['host'],
               'printer_serial_sha256':hashlib.sha256(printer['serial'].encode()).hexdigest()}
    write_private(output/'gateway.json',gateway)
    write_private(output/'controller.pem',certificate)
    write_private(output/'controller-key.pem',read_file(Path(manifest['key']), private=True, maximum=16384))
    write_private(output/'host.json',host)
    write_private(output/'host.endpoint',f'wss://{hostname}/studio/v3/host\n'.encode())
    write_private(output/'Studio Remote Pairing.json',pairing)
    write_private(output/'edge-secrets.json',{'APP_AUTH_V3':authorization(app_user,app_secret),'HOST_AUTH_V3':authorization(host_user,host_secret),'LEGACY_DISABLED':'true'})
    print(json.dumps({'prepared':True,'hostname':hostname,'secrets_in_output':False,'printer_commands':0}))


if __name__ == '__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--manifest',type=Path,required=True)
    p.add_argument('--printer',type=Path,required=True)
    p.add_argument('--hostname',required=True)
    p.add_argument('--output',type=Path,required=True)
    a=p.parse_args()
    try: prepare(a.manifest,a.printer,a.hostname,a.output)
    except (OSError,ValueError,KeyError): raise SystemExit('pairing_preparation_failed') from None
