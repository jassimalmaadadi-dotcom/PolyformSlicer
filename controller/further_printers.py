"""Private Companion fleet inventory and status-only dashboard observations.

Each paired mobile installation owns its registered printer metadata. Only
private LAN addresses and the two existing gateway ports become destinations.
Printer credentials and all printer-control paths stay with their existing
owners. Mobile selections and timestamped observations live in memory.
"""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import threading
import unicodedata
import uuid

NAME = 'further-printers.json'
MAX_PRINTERS = 7
MAX_BYTES = 48 * 1024
MAX_OWNERS = 8
FRESH_SECONDS = 30
DEVICE_CLASSES = ("ipad", "iphone")
_MISSING = object()
STATES = frozenset(("idle", "preparing", "printing", "paused", "finished", "failed", "connected", "offline", "unknown"))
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


def _read_private_json(path, maximum=MAX_BYTES):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except FileNotFoundError:
        return _MISSING
    with os.fdopen(fd, 'rb') as source:
        info = os.fstat(source.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600 or
                info.st_nlink != 1 or info.st_size > maximum):
            raise ValueError('private_printer_list_required')
        raw = source.read(maximum + 1)
        if len(raw) > maximum:
            raise ValueError("private_printer_list_required")
    try:
        return json.loads(raw)
    except RecursionError:
        raise ValueError("invalid_printer_list") from None


def read_document(path, scope=None):
    value = _read_private_json(path)
    if value is _MISSING:
        return document([])
    if type(value) is dict and 'scope' in value:
        saved = _digest(value.pop('scope'))
        if scope is not None and scope != saved:
            return document([])
    elif scope is not None and type(value) is dict and value.get('schema_version') == 3:
        raise ValueError('pairing_scope_required')
    return validate_document(value)


def write_document(path, value, scope=None):
    """Replaces the list in one step; the previous list stays if anything fails."""
    verified = validate_document(value)
    if scope is not None:
        verified = dict(verified, scope=_digest(scope))
    _write_private_json(path, verified)
    return value


def _write_private_json(path, value):
    path = Path(path)
    raw = json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
    if len(raw) > MAX_BYTES:
        raise ValueError('invalid_printer_list')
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


def read(path):
    return route_hosts(read_document(path))


def write(path, values):
    # Used by setup/qualification to seed a standalone legacy document.
    return parse(write_document(path, document(values)))


def _keys(value, fields):
    if type(value) is not dict or set(value) != set(fields.split()):
        raise ValueError('invalid_printer_list')


def _digest(value):
    if type(value) is not str or not re.fullmatch(r'[0-9a-f]{64}', value):
        raise ValueError('invalid_printer_list')
    return value


def _uuid(value):
    if type(value) is not str or len(value) != 36:
        raise ValueError('invalid_printer_list')
    parsed = uuid.UUID(value)
    if str(parsed) != value or parsed.version != 4:
        raise ValueError('invalid_printer_list')
    return value


def member(value):
    _keys(value, 'id host name')
    _digest(value['id'])
    host(value['host'])
    name = value['name']
    if (type(name) is not str or not 1 <= len(name) <= 80 or name.strip() != name or
            any(unicodedata.category(ch) in ('Cc', 'Cf', 'Cs', 'Zl', 'Zp') for ch in name)):
        raise ValueError('invalid_printer_list')
    return value


def primary_member(serial, address, name='Paired printer'):
    identity = hashlib.sha256(serial.encode('ascii')).hexdigest()
    try:
        return member({'id': identity, 'host': address, 'name': name})
    except ValueError:
        return member({'id': identity, 'host': address, 'name': 'Paired printer'})


def _members(values):
    if type(values) is not list or len(values) > MAX_PRINTERS + 1:
        raise ValueError('invalid_printer_list')
    for value in values:
        member(value)
    for key in ('id', 'host'):
        if len({v[key] for v in values}) != len(values):
            raise ValueError('invalid_printer_list')
    return values


def registered(record):
    rows = {record['primary']['id']: record['primary']}
    for owner in record['owners']:
        for row in owner['printers']:
            if row['id'] == record['primary']['id']:
                row = dict(row, host=record['primary']['host'])
            rows[row['id']] = row
    addresses = {row['host'] for row in rows.values()}
    if len(addresses) != len(rows):
        raise FleetConflict('fleet_address_conflict')
    for address in record['legacy_hosts']:
        if address not in addresses:
            key = 'legacy-' + address
            rows[key] = {'id': key, 'host': address, 'name': 'Registered printer'}
    return rows


def validate_document(value):
    if type(value) is not dict or type(value.get('schema_version')) is not int:
        raise ValueError('invalid_printer_list')
    if value['schema_version'] == 1:
        parse(value)
    elif value['schema_version'] in (2, 3):
        fields = 'schema_version primary legacy_hosts owners'
        if value['schema_version'] == 3:
            fields += ' paired_devices'
            paired = value.get('paired_devices')
            if type(paired) is not list or paired != [cls for cls in DEVICE_CLASSES if cls in paired]:
                raise ValueError('invalid_paired_devices')
        _keys(value, fields)
        member(value['primary'])
        hosts(value['legacy_hosts'])
        owners = value['owners']
        if type(owners) is not list or len(owners) > MAX_OWNERS:
            raise ValueError('invalid_printer_list')
        seen = set()
        for owner in owners:
            _keys(owner, 'owner printers')
            identity = _digest(owner['owner'])
            if identity in seen or not _members(owner['printers']):
                raise ValueError('invalid_printer_list')
            seen.add(identity)
        registered(value)
    else:
        raise ValueError('invalid_printer_list')
    return value


def claimed_addresses(record):
    primary = record['primary']
    return {primary['host']} | {row['host'] for owner in record['owners'] for row in owner['printers']
                                if row['id'] != primary['id']}


def route_hosts(record):
    if record['schema_version'] == 1:
        return parse(record)
    # A shared printer may have independently saved addresses on different clients.
    # Admit each claim while it exists; all traffic still uses the existing owner tunnel.
    primary = record['primary']
    addresses = [address for address in record['legacy_hosts'] if address != primary['host']]
    for owner in record['owners']:
        addresses.extend(row['host'] for row in owner['printers']
                         if row['id'] != primary['id'] and row['host'] != primary['host'])
    return list(dict.fromkeys(addresses))


class FileStore:
    def __init__(self, path, scope_key=None):
        self.path = Path(path)
        self.scope = hashlib.sha256(scope_key).hexdigest() if scope_key is not None else None

    def read_document(self):
        return read_document(self.path, self.scope)

    def write_document(self, value):
        return write_document(self.path, value, self.scope)


    def _history_path(self):
        return self.path.with_name(f'pairing-history-{self.scope}.json')

    def begin_pairing_history(self):
        # Call only while minting fresh credentials, before a device can receive them.
        if self.scope is None:
            raise ValueError('pairing_scope_required')
        path = self._history_path()
        if os.path.lexists(path):
            return None  # Resuming setup must never reset a previous issuance.
        _write_private_json(path, {'schema_version': 1, 'scope': self.scope, 'issued_count': 0})
        return path

    def pairing_history_complete(self, paired):
        if self.scope is None:
            return False
        try:
            saved = _read_private_json(self._history_path(), maximum=512)
            _keys(saved, 'schema_version scope issued_count')
            return (type(saved['schema_version']) is int and saved['schema_version'] == 1 and
                    saved['scope'] == self.scope and type(saved['issued_count']) is int and
                    0 <= saved['issued_count'] <= len(paired))
        except (OSError, ValueError):
            return False

    def _tunnel_marker(self, device):
        if self.scope is None or device not in DEVICE_CLASSES:
            raise ValueError('invalid_paired_device')
        path = self.path.with_name(f'paired-device-{self.scope}-{device}.json')
        return path, {'schema_version': 1, 'scope': self.scope, 'device_class': device}

    def confirm_tunnel_device(self, device):
        # The separate connector process never edits the controller's roster.
        # A delayed connector from a revoked generation can write only its old marker.
        path, value = self._tunnel_marker(device)
        _write_private_json(path, value)

    def confirmed_tunnel_devices(self):
        confirmed = []
        if self.scope is not None:
            for device in DEVICE_CLASSES:
                path, value = self._tunnel_marker(device)
                try:
                    saved = _read_private_json(path, maximum=512)
                    if saved == value and type(saved['schema_version']) is int:
                        confirmed.append(device)
                except (OSError, ValueError):
                    continue
        return confirmed


class FleetConflict(ValueError):
    pass


class PrinterFleet:
    """One private registry writer per running owner service; all telemetry is ephemeral."""
    def __init__(self, store, primary, controller_session, clock):
        self.store, self.primary = store, member(primary)
        self.controller_session, self.clock = controller_session, clock
        self.lock = threading.Lock()
        self.revisions = {}
        self.live = {}
        self.before_removal = None

    def _record(self, previous=None):
        if previous is None:
            try:
                previous = self.store.read_document()
            except (TypeError, ValueError):
                raise OSError('printer_list_unavailable') from None
        if previous['schema_version'] == 1:
            return {'schema_version': 3, 'primary': self.primary,
                    'legacy_hosts': previous['hosts'], 'owners': [], 'paired_devices': []}
        # Only the local setup determines which printer is primary after retargeting.
        return dict(previous, schema_version=3, primary=self.primary, paired_devices=previous.get('paired_devices', []))

    def bind_primary(self):
        # Upgrade old address-only files and bind the gateway to the installed primary.
        with self.lock:
            previous = self.store.read_document()
            record = self._record(previous)
            claimed = claimed_addresses(record)
            record['legacy_hosts'] = [v for v in record['legacy_hosts'] if v not in claimed]
            if previous != record and (record['paired_devices'] or record['legacy_hosts'] or record['owners'] or
                                       previous.get('hosts') or previous.get('legacy_hosts')):
                self.store.write_document(validate_document(record))

    def confirm_device(self, device):
        """Called only after a class-labeled request or tunnel has authenticated."""
        if device not in DEVICE_CLASSES:
            raise ValueError('invalid_paired_device')
        with self.lock:
            record = self._record()
            if device not in record['paired_devices']:
                paired = sorted([*record['paired_devices'], device])
                self.store.write_document(validate_document(dict(record, paired_devices=paired)))

    def legacy(self, submitted=None):
        with self.lock:
            record = self._record()
            if submitted is None:
                return route_hosts(record)[:MAX_PRINTERS]
            values = hosts(submitted)
            claimed = claimed_addresses(record)
            retained = list(dict.fromkeys(record['legacy_hosts'] + [v for v in values if v not in claimed]))
            if retained != record['legacy_hosts']:
                if len(retained) > MAX_PRINTERS:
                    raise FleetConflict('fleet_limit_reached')
                self.store.write_document(validate_document(dict(record, legacy_hosts=retained)))
            # Old apps require an exact echo. GET exposes the effective union.
            return values

    def publish(self, body):
        _keys(body, 'schema_version installation_id device_class session_id controller_session_id revision printers selected_printer_id observations')
        if type(body['schema_version']) is not int or body['schema_version'] != 1:
            raise ValueError('invalid_printer_list')
        if _uuid(body['controller_session_id']) != self.controller_session:
            raise FleetConflict('fleet_session_changed')
        installation = _uuid(body['installation_id'])
        device, session, revision = body['device_class'], _uuid(body['session_id']), body['revision']
        if device not in ('ipad', 'iphone') or type(revision) is not int or not 1 <= revision <= 2**53 - 1:
            raise ValueError('invalid_printer_list')
        owner = hashlib.sha256(f'{device}/{installation}'.encode('ascii')).hexdigest()
        printers = _members(body['printers'])
        own = {row['id'] for row in printers}
        selected, observations = body['selected_printer_id'], body['observations']
        if selected is not None and _digest(selected) not in own:
            raise ValueError('invalid_printer_list')
        if type(observations) is not list or len(observations) > len(own):
            raise ValueError('invalid_printer_list')
        seen = {}
        for item in observations:
            _keys(item, 'id state age_seconds')
            key, state, age = _digest(item['id']), item['state'], item['age_seconds']
            if (key not in own or key in seen or type(state) is not str or state not in STATES or
                    type(age) is not int or not 0 <= age < FRESH_SECONDS):
                raise ValueError('invalid_printer_list')
            seen[key] = (age, state)
        with self.lock:
            if revision <= self.revisions.get(owner, 0):
                raise FleetConflict('fleet_revision_stale')
            # Bound even clients that only publish empty rosters. Restart resets the session fence.
            if owner not in self.revisions and len(self.revisions) >= 128:
                raise FleetConflict('fleet_limit_reached')
            record = self._record()
            previous = next((item['printers'] for item in record['owners'] if item['owner'] == owner), [])
            updated = dict(record)
            if printers != previous:
                owners = [item for item in record['owners'] if item['owner'] != owner]
                if printers:
                    owners.append({'owner': owner, 'printers': printers})
                if len(owners) > MAX_OWNERS:
                    raise FleetConflict('fleet_limit_reached')
                updated['owners'] = owners
                # Once any modern owner claims an unscoped address, its lifetime
                # follows explicit ownership. Other devices' references survive removal.
                claimed = claimed_addresses(updated)
                updated['legacy_hosts'] = [v for v in record['legacy_hosts'] if v not in claimed]
            if device not in record['paired_devices']:
                updated['paired_devices'] = sorted([*record['paired_devices'], device])
            if updated != record:
                validate_document(updated)
                if self.before_removal is not None:
                    kept = {(p["id"], p["host"]) for p in printers}
                    removed = {p["id"] for p in previous if (p["id"], p["host"]) not in kept}
                    if removed:
                        remaining = {p["id"] for item in updated["owners"] for p in item["printers"]}
                        self.before_removal(owner, removed, remaining)
                self.store.write_document(updated)
            now = self.clock()
            self.revisions[owner] = revision
            self.live[owner] = (now, {'device_class': device, 'session_id': session,
                                      'selected_printer_id': selected},
                                {key: (now-age, state) for key, (age, state) in seen.items()})
        return {'schema_version': 1, 'accepted': True}

    def owner_present(self, owner):
        with self.lock:
            current = self.live.get(owner)
            return current is not None and 0 <= self.clock() - current[0] < FRESH_SECONDS

    def registered_hosts(self, owner=None, session=None):
        """Only explicit mobile roster entries count, never legacy IPs or dashboard picks."""
        with self.lock:
            if owner is not None:
                live = self.live.get(owner)
                if (live is None or live[1]["session_id"] != session or
                        not 0 <= self.clock() - live[0] < FRESH_SECONDS):
                    return {}
            record = self._record()
            canonical = registered(record)
            return {row['id']: row['host'] for item in record['owners']
                    if owner is None or item['owner'] == owner for row in item['printers']
                    if row['id'] != self.primary['id'] and row['host'] == canonical[row['id']]['host']}

    def snapshot(self, primary_state=None):
        with self.lock:
            record = self._record()
            rows = registered(record)
            paired = set(record['paired_devices'])
            if isinstance(self.store, FileStore):
                paired.update(self.store.confirmed_tunnel_devices())
            devices, latest = [], {}
            now = self.clock()
            for owner, (received, device, observations) in list(self.live.items()):
                if not 0 <= now - received < FRESH_SECONDS:
                    del self.live[owner]
                    continue
                devices.append(device)
                for key, (stamp, state) in observations.items():
                    # A failed path on one mobile cannot outweigh another reader's
                    # authenticated fresh printer report. Age breaks ties within each tier.
                    rank = 0 if state == 'unknown' else 1 if state == 'offline' else 2 if state == 'connected' else 3
                    evidence = (rank, stamp, state)
                    if 0 <= now - stamp < FRESH_SECONDS and (key not in latest or evidence > latest[key]):
                        latest[key] = evidence
            members = []
            for key, row in rows.items():
                first = key == self.primary['id']
                state = latest.get(key, (0, 0, 'unknown'))[2]
                if first and primary_state in STATES and primary_state != 'unknown':
                    state = primary_state
                members.append(dict(row, primary=first, state=state))
            devices.sort(key=lambda item: (item['device_class'], item['session_id']))
            result = {'schema_version': 1, 'expires_after_seconds': FRESH_SECONDS,
                      'printers': members, 'devices': devices, 'paired_devices': sorted(paired),
                      'pairing_history_complete': self.store.pairing_history_complete(paired)}
            if self.store.scope is not None:
                result['pairing_scope'] = self.store.scope
            return result


class Destinations:
    """What the gateway may dial for further printers, re-read when the file changes.

    Any problem with the file means no further destinations. The first
    printer's destinations never depend on this file.
    """
    def __init__(self, path, scope_key=None):
        self.path = Path(path)
        self.store = FileStore(self.path, scope_key)
        self.stamp = None
        self.value = frozenset()

    def __call__(self):
        try:
            info = os.stat(self.path, follow_symlinks=False)
            stamp = (info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_size)
        except OSError:
            self.stamp, self.value = None, frozenset()
            return self.value
        if stamp != self.stamp:
            try:
                self.value = targets(route_hosts(self.store.read_document()))
            except (OSError, ValueError, TypeError):
                self.value = frozenset()
            self.stamp = stamp
        return self.value
