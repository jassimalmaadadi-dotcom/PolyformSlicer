"""Further printers of the same owner: more destinations for the paired pipe.

Studio Companion was set up for one printer. Its status and camera ports are in
the sealed gateway configuration and stay there. An iPad that holds more
printers registers their home-network addresses with the controller service
over its authenticated owner API; this module keeps that list and turns it
into destinations for the gateway: the status port and the camera port of each
address, nothing else.

The Mac stays a pipe. It never holds a further printer's access code and never
reads its traffic: the iPad's own TLS session, pinned to that printer's
identity, runs end to end through it. The list only decides which home-network
addresses may be dialed, on which two ports.
"""
import ipaddress
import json
import os
from pathlib import Path
import stat
import tempfile

NAME = 'further-printers.json'
MAX_PRINTERS = 7
MAX_BYTES = 4096
# The printer's authenticated status stream and its camera stream.
PORTS = (8883, 322)
HOME_NETWORKS = tuple(ipaddress.ip_network(x) for x in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'))


def host(value):
    """One home-network IPv4 address in its canonical text form."""
    if type(value) is not str or not 7 <= len(value) <= 15:
        raise ValueError('invalid_printer_address')
    address = ipaddress.IPv4Address(value)
    if str(address) != value or not any(address in network for network in HOME_NETWORKS):
        raise ValueError('invalid_printer_address')
    return value


def hosts(values):
    """A list of distinct addresses, in the order given."""
    if type(values) is not list or len(values) > MAX_PRINTERS:
        raise ValueError('invalid_printer_list')
    checked = [host(value) for value in values]
    if len(set(checked)) != len(checked):
        raise ValueError('invalid_printer_list')
    return checked


def document(values):
    return {'schema_version': 1, 'hosts': hosts(values)}


def parse(value):
    if type(value) is not dict or set(value) != {'schema_version', 'hosts'} or value['schema_version'] != 1 or \
            type(value['schema_version']) is not int:
        raise ValueError('invalid_printer_list')
    return hosts(value['hosts'])


def targets(values):
    return frozenset((address, port) for address in values for port in PORTS)


def read(path):
    """The saved list. A missing file is an empty list; anything else unexpected is an error."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except FileNotFoundError:
        return []
    with os.fdopen(fd, 'rb') as source:
        info = os.fstat(source.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600 or
                info.st_nlink != 1 or info.st_size > MAX_BYTES):
            raise ValueError('private_printer_list_required')
        raw = source.read(MAX_BYTES + 1)
    return parse(json.loads(raw))


def write(path, values):
    """Replaces the list in one step; the previous list stays if anything fails."""
    path = Path(path)
    raw = json.dumps(document(values), sort_keys=True, separators=(',', ':')).encode('ascii')
    parent = path.parent
    info = os.stat(parent, follow_symlinks=False)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError('private_directory_required')
    fd, temporary = tempfile.mkstemp(prefix='.' + path.name + '.', dir=parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            os.fchmod(stream.fileno(), 0o600)
            stream.write(raw); stream.flush(); os.fsync(stream.fileno())
        os.replace(temporary, path)
    except BaseException:
        try: os.unlink(temporary)
        except OSError: pass
        raise
    return parse(json.loads(raw))


class Destinations:
    """What the gateway may dial for further printers, re-read when the file changes.

    Any problem with the file means no further destinations. The first
    printer's destinations never depend on this file.
    """
    def __init__(self, path):
        self.path = Path(path)
        self.stamp = None
        self.value = frozenset()

    def __call__(self):
        try:
            info = os.stat(self.path, follow_symlinks=False)
            stamp = (info.st_ino, info.st_mtime_ns, info.st_size)
        except OSError:
            self.stamp, self.value = None, frozenset()
            return self.value
        if stamp != self.stamp:
            try:
                self.value = targets(read(self.path))
            except (OSError, ValueError, TypeError):
                self.value = frozenset()
            self.stamp = stamp
        return self.value
