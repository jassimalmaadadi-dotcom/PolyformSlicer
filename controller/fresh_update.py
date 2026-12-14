"""Update the one Studio Companion app in place, keeping this Mac's identity and pairings.

The fresh Companion is one app at one path: launchd starts its two services from
it, and the owner opens the same app to pair an iPad. An update therefore keeps
that path, except when migrating the former default filename to the branded filename. Both services stop, the app is replaced by a newer signed build, the
private records that name the app's exact bytes are rewritten, both
services start, and both must report the new build. The Mac's identity and
token, its certificates, the relay and gateway credentials, the paired iPads,
the printer choice, state and logs are never touched. If the new build does not
come up healthy, the previous app and records are put back and started again.

`inspect` only reads. `apply` needs the plan digest that `inspect` printed.
`recover` finishes putting things back after a crash in the middle, for an app
update and for a printer switch or reroute (they share the journal, see
fresh_transaction). Operator-directed rollback is separate. The installed
mac_update agent admits signed downloads for a strict forward-only night
install when the window is closed and the controller is idle.
An install that predates the night agent gets it added once, as part of the
update, and a rollback removes it again (§7.3, review relay #14).
No download, no signing, no printer command.
"""
import argparse
import ctypes
from contextlib import contextmanager, ExitStack
from datetime import datetime
import http.client
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sqlite3
import ssl
import stat
import subprocess
import tempfile
import time
import uuid
from .companion_identity import identity
from .fresh_install import (KIND, LABEL, REMOTE_LABEL, UPDATE_LABEL, FreshInstaller, Runtime, SetupError, canonical, digest,
                            legacy_paths, qualified_file, read_private, reject_legacy, require, service_definitions, write_once)
from .fresh_transaction import (FreshServices, Transaction, connector_ready, health_probes, operation_of,
                                pairing_fence, termination_deferred, update_activity)

LABELS = (LABEL, REMOTE_LABEL)
NIGHT_HOURS = (3, 5)
STATUS = 'update-status.json'
WORK = '.studio-companion-update'
LEGACY_APP_NAME = 'PolyformSlicer Companion.app'
BRANDED_APP_NAME = 'Polyform Slicer Companion.app'
# The private records that name the app's exact bytes; an update rewrites these and nothing else.
RECORDS = ('installation.json', 'worker.json', 'setup-intent.json', 'Studio Companion Setup.json')
QUIET = {'stdin': subprocess.DEVNULL, 'stdout': subprocess.DEVNULL, 'stderr': subprocess.DEVNULL}


def pairing_record(name):
    return name in ('further-printers.json', 'print-printers.json') or re.fullmatch(
        r'(pairing-history-[0-9a-f]{64}|paired-device-[0-9a-f]{64}-(ipad|iphone))\.json', name)


def directory_id(path):
    info = path.lstat()
    require(path.resolve(strict=True) == path and stat.S_ISDIR(info.st_mode)
            and info.st_uid == os.geteuid(), 'update_directory_changed')
    return [info.st_dev, info.st_ino]


def atomic_rename(source, target, *, swap=False):
    """An unsupported filesystem must fail without ever removing the installed path."""
    libc = ctypes.CDLL(None, use_errno=True)
    if hasattr(libc, 'renamex_np'):
        # Darwin RENAME_SWAP and RENAME_EXCL.
        result = libc.renamex_np(os.fsencode(source), os.fsencode(target), 2 if swap else 4)
    elif hasattr(libc, 'renameat2'):
        # Linux offline fixtures, RENAME_EXCHANGE and RENAME_NOREPLACE.
        result = libc.renameat2(-100, os.fsencode(source), -100, os.fsencode(target), 2 if swap else 1)
    else:
        raise SetupError('atomic_rename_unavailable')
    if result:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def copy_app(source, target):
    subprocess.run(['/usr/bin/ditto', str(source), str(target)], check=True, timeout=900, **QUIET)


def other_processes(app, services):
    """Processes running from the app that are not the two services (an open Companion window)."""
    result = subprocess.run(['/bin/ps', '-axo', 'pid=,ppid=,command='], check=True, capture_output=True, text=True, timeout=10)
    rows = [line.split(None, 2) for line in result.stdout.splitlines()]
    mine = {int(pid): int(parent) for pid, parent, command in (row for row in rows if len(row) == 3) if command.startswith(str(app) + '/')}
    owned = set(services)
    while True:
        more = {pid for pid, parent in mine.items() if parent in owned and pid not in owned}
        if not more: break
        owned |= more
    return sorted(set(mine) - owned)


def install_metadata(runtime):
    """Called after Runtime verifies the package, its identifier, team and sealed files."""
    path = runtime.app/'Contents/Info.plist'
    fingerprint = qualified_file(path, 1 << 20)
    raw = path.read_bytes()
    require(digest(raw) == fingerprint, 'install_metadata_invalid')
    try:
        info = plistlib.loads(raw)
    except (ValueError, TypeError, plistlib.InvalidFileException):
        raise SetupError('install_metadata_invalid') from None
    require(type(info) is dict and info.get('CFBundleIdentifier') == 'org.polyform.Studio.ControllerPrinterLink'
            and info.get('CFBundleExecutable') == runtime.helper.name == 'studio-printer-link'
            and info.get('StudioFreshSetupAvailable') is True and 'StudioSetupContextPath' not in info,
            'install_metadata_invalid')
    build = info.get('CFBundleVersion')
    require(type(build) is str and re.fullmatch(r'[1-9][0-9]{0,8}', build), 'install_metadata_invalid')
    return {'number': build, 'info_sha256': fingerprint}


def check_activity_database(stack, path, table, *, lock, require_terminal=False, primary_observed=None):
    """Read the live ledger including WAL entries. Never create a database or ignore a live WAL."""
    before = path.lstat()
    require(path.resolve(strict=True) == path and stat.S_ISREG(before.st_mode)
            and stat.S_IMODE(before.st_mode) == 0o600 and before.st_uid == os.geteuid()
            and before.st_nlink == 1, 'update_activity_unavailable')
    wal, shm = (Path(str(path) + suffix) for suffix in ('-wal', '-shm'))
    for sidecar in (wal, shm, Path(str(path) + '-journal')):
        require(not sidecar.is_symlink(), 'update_activity_unavailable')
    mode = '?mode=rw' if lock else '?mode=ro'
    if not lock:
        # Opening a dormant WAL database normally can create sidecars even in
        # read-only mode. Only use an immutable snapshot when there is no WAL.
        if not wal.exists():
            mode += '&immutable=1'
        else:
            require(shm.exists(), 'update_activity_unavailable')
    db = sqlite3.connect(path.as_uri() + mode, uri=True, timeout=0, isolation_level=None)
    stack.callback(db.close)
    db.execute('PRAGMA trusted_schema=OFF')
    db.execute('BEGIN IMMEDIATE' if lock else 'BEGIN')
    require(db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone(),
            'update_activity_unavailable')
    busy = "state IN ('accepted','awaiting_execution','running','pending','queued','prepared','creating','uploading'," \
           "'sending','sent','dispatching','executing','active','in_progress','receiving','staging','transferring','preparing','paused','starting','stopping','waiting')"
    unresolved = "state IN ('uncertain','attention','unconfirmed')"
    arguments = ()
    if table == 'jobs':
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='print_resolutions'").fetchone():
            unresolved += " AND NOT (kind='print' AND EXISTS (SELECT 1 FROM print_resolutions WHERE job=jobs.id))"
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='task_control_requests'").fetchone():
            require(not db.execute("SELECT 1 FROM task_control_requests WHERE state IN "
                                   "('accepted','running','uncertain') LIMIT 1").fetchone(), 'update_busy')
    elif table == 'artifact_transfers':
        # Expiration is normally lazy on the next transfer request. Apply the
        # same idle cutoff without cancelling or editing an abandoned upload.
        if any(column[1] == 'touched' for column in db.execute('PRAGMA table_info(artifact_transfers)')):
            from .server.artifact_transfers import IDLE_SECONDS
            busy += " AND (typeof(touched) NOT IN ('integer','real') OR touched > ?)"
            arguments = (time.time() - IDLE_SECONDS,)
    else:
        unresolved += " AND acknowledged=0"
    # The table name comes only from the fixed list in _install_idle.
    require(not db.execute(f'SELECT 1 FROM {table} WHERE ({busy}) OR ({unresolved}) LIMIT 1', arguments).fetchone(),
            'update_busy')
    if primary_observed is not None and db.execute("SELECT 1 FROM lan_print_jobs WHERE state='printing' LIMIT 1").fetchone():
        # An unattended upgrade needs an idle or terminal report newer than each confirmed start.
        require(primary_observed > 0 and not db.execute("""SELECT 1 FROM lan_print_jobs WHERE state='printing'
            AND (typeof(updated_at) NOT IN ('integer','real') OR updated_at <= 0 OR updated_at >= ?) LIMIT 1""",
            (primary_observed,)).fetchone(), 'update_printer_confirmation_required')
    if require_terminal and db.execute("SELECT 1 FROM lan_print_jobs WHERE state='printing' LIMIT 1").fetchone():
        # A start receipt outlives the mobile roster. The secondary's own
        # authenticated reader records a terminal observation per job. Never
        # infer completion from an expired heartbeat or an older idle snapshot.
        require(db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='secondary_print_terminal'").fetchone(),
                'update_printer_confirmation_required')
        unverified = db.execute("""SELECT 1 FROM lan_print_jobs AS j WHERE j.state='printing'
            AND NOT EXISTS (SELECT 1 FROM secondary_print_terminal AS t
                WHERE t.job_id=j.job_id AND typeof(t.observed_at) IN ('integer','real')
                AND typeof(j.updated_at) IN ('integer','real') AND j.updated_at>0
                AND t.observed_at>j.updated_at AND t.observed_at<=?) LIMIT 1""", (time.time(),)).fetchone()
        require(not unverified, 'update_printer_confirmation_required')
    after = path.lstat()
    require((before.st_dev, before.st_ino) == (after.st_dev, after.st_ino)
            and ('immutable' not in mode or (not wal.exists() and before.st_mtime_ns == after.st_mtime_ns)),
            'update_activity_unavailable')


def local_activity(plan):
    """Apply only. Read the installed controller's cached status, never a printer or relay endpoint."""
    probe = plan['health'][LABEL]
    private = Path(probe['config']).parent
    require(probe['port'] == 9443 and Path(probe['config']) == private/'controller.json', 'update_activity_unavailable')
    cert = read_private(private/'controller.pem', 16384).decode('ascii')
    require(digest(ssl.PEM_cert_to_DER_cert(cert)) == probe['certificate_sha256'], 'update_activity_unavailable')
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_verify_locations(cadata=cert)
    connection = http.client.HTTPSConnection('127.0.0.1', 9443, context=context, timeout=5)
    try:
        connection.connect()
        require(digest(connection.sock.getpeercert(binary_form=True)) == probe['certificate_sha256'],
                'update_activity_unavailable')
        config = json.loads(read_private(private/'controller.json', 8192))
        connection.request('GET', '/v1/status', headers={'Authorization': 'Bearer ' + config['bearer_token']})
        response = connection.getresponse()
        raw = response.read(262145)
        require(response.status == 200 and len(raw) <= 262144, 'update_activity_unavailable')
        return json.loads(raw)
    finally:
        connection.close()


def check_cached_status(value, plan, private):
    """A confirmed start can remain in the ledger indefinitely. Use a fresh report for actual activity."""
    config = json.loads(read_private(private/'controller.json', 8192))
    require(type(value) is dict and value.get('ok') is True and value.get('controller_id') == config['controller_id']
            and type(value.get('companion_build')) is dict
            and value['companion_build'].get('build_id') == plan['previous_build']
            and type(value.get('lan_print')) is dict and 'blocking_state' in value['lan_print']
            and type(value.get('unresolved_print_ids')) is list and 'printer' in value, 'update_activity_unavailable')
    require(value['lan_print']['blocking_state'] is None and not value['unresolved_print_ids'], 'update_busy')
    # Mobile observations expire independently of the helper. Prefer the live
    # controller's own reports, including a child whose owner just left.
    activity = value.get('secondary_printer_activity', [])
    require(type(activity) is list, 'update_activity_unavailable')
    observed_ids = set()
    for item in activity:
        require(type(item) is dict and type(item.get('printer_serial_sha256')) is str and
                re.fullmatch('[0-9a-f]{64}', item['printer_serial_sha256']) and
                item['printer_serial_sha256'] not in observed_ids and type(item.get('state')) is str,
                'update_activity_unavailable')
        observed_ids.add(item['printer_serial_sha256'])
        require(item['state'] not in ('preparing', 'printing', 'paused'), 'update_busy')
        require(item['state'] in ('idle', 'finished', 'failed', 'unknown', 'offline', 'connected'),
                'update_activity_unavailable')
    fleet = value.get('printer_fleet')
    if fleet is not None:
        require(type(fleet) is dict and type(fleet.get('printers')) is list, 'update_activity_unavailable')
        for member in fleet['printers']:
            require(type(member) is dict, 'update_activity_unavailable')
            for field in ('state', 'print_files_state'):
                require(member.get(field) not in ('preparing', 'printing', 'paused'), 'update_busy')
    printer = value['printer']
    if printer is None:
        return  # No main printer connected. The durable ledgers must still be idle.
    require(type(printer) is dict and type(printer.get('observed_at')) is str, 'update_activity_unavailable')
    observed = datetime.fromisoformat(printer['observed_at'].replace('Z', '+00:00'))
    require(observed.tzinfo is not None and -5 <= time.time() - observed.timestamp() <= 30,
            'update_activity_unavailable')
    require(printer.get('state') not in ('preparing','printing','paused'), 'update_busy')
    require(printer.get('state') in ('idle','finished','failed'), 'update_activity_unavailable')


class FreshUpdater:
    def __init__(self, root, launch_agents, services, *, runtime=Runtime, copy=copy_app, others=other_processes,
                 legacy=(), fault=lambda phase: None, activity=local_activity):
        self.root, self.private, self.launch_agents = Path(root), Path(root)/'private', Path(launch_agents)
        self.services, self.runtime, self.copy, self.others, self.legacy, self.fault = services, runtime, copy, others, tuple(legacy), fault
        self.journal = self.private/'update.json'
        self.staging_claim = self.private/'update-staging.json'
        self.activity = activity
        self.transaction = Transaction(self.private, self.launch_agents, services, fault=lambda phase: self.fault(phase))

    @staticmethod
    def _team(runtime_object):
        return json.loads((runtime_object.app/'Contents/Resources/FreshRuntime/manifest.json').read_bytes())['team']

    @staticmethod
    def _build(runtime_object):
        value = identity(runtime_object.source/'controller/companion-build.json')
        require(value['version'] != 'development', 'release_identity_required')
        return value

    def inspect(self, candidate, *, install=False):
        reject_legacy(self.legacy)
        candidate = Path(candidate)
        manifest_path = self.private/'installation.json'
        manifest_raw = read_private(manifest_path); manifest = json.loads(manifest_raw)
        require(type(manifest) is dict and manifest.get('kind') == KIND and manifest.get('schema_version') == 1, 'fresh_installation_required')
        app = Path(manifest['app'])
        require(candidate.is_absolute() and candidate.resolve(strict=True) == candidate and candidate.suffix == '.app' and
                candidate != app and not candidate.is_relative_to(app.parent/WORK), 'separate_candidate_required')
        # The installed app and every record it is bound to are exactly as set up.
        current = self.runtime(app)
        require(manifest['runtime_sha256'] == current.manifest_hash and str(current.app) == str(app), 'runtime_file_changed')
        helper = current.helper
        for path, seal in manifest['files'].items():
            observed = digest(read_private(path)) if seal['private'] else qualified_file(path)
            require(observed == seal['sha256'], 'installation_file_changed')
        definitions = service_definitions(self.root, helper, current.source)
        for label in LABELS:
            require(FreshInstaller._agent_bytes(self.launch_agents/(label + '.plist')) ==
                    plistlib.dumps(definitions[label], sort_keys=True), 'service_definition_changed')
        # The night agent: exact when present; an older install gets it once (migration).
        night = self.launch_agents/(UPDATE_LABEL + '.plist')
        night_raw = plistlib.dumps(definitions[UPDATE_LABEL], sort_keys=True)
        if night.exists() or night.is_symlink():
            require(FreshInstaller._agent_bytes(night) == night_raw, 'service_definition_changed'); add_agents = {}
        else: add_agents = {UPDATE_LABEL: night_raw.hex()}
        new = self.runtime(candidate)
        require(self._team(new) == self._team(current), 'release_owner_mismatch')
        require(new.manifest_hash != current.manifest_hash, 'already_installed')
        require(new.helper.relative_to(new.app) == helper.relative_to(app) and
                new.source.relative_to(new.app) == current.source.relative_to(app), 'service_definition_changed')
        before, after = self._build(current), self._build(new)
        if install:
            require(not candidate.is_relative_to(app) and not app.is_relative_to(candidate), 'separate_candidate_required')
            installed, offered = install_metadata(current), install_metadata(new)
            require(int(offered['number']) > int(installed['number']), 'newer_build_required')
        schema = before['data_write']
        require(after['data_read_min'] <= schema <= after['data_read_max'] and after['data_write'] == schema and
                before['remote_protocol'] == after['remote_protocol'] == 3 and after['client_min'] <= 2 <= after['client_max'],
                'incompatible_release')
        # Only the old default filename is eligible. Custom install names and the
        # generic night-update staging name retain their existing path.
        destination = app
        if not install and app.name == LEGACY_APP_NAME and candidate.name == BRANDED_APP_NAME:
            destination = app.with_name(BRANDED_APP_NAME)
            require(destination == candidate or not os.path.lexists(destination), 'branded_app_already_exists')
        new_helper = destination / helper.relative_to(app)
        new_source = destination / current.source.relative_to(app)
        # Keep all enrollment and printer records bound to the same signed identity.
        worker_path = Path(manifest['worker_config']); worker_raw = read_private(worker_path); worker = json.loads(worker_raw)
        require(worker['lan_print']['executable'] == str(helper) and worker['lan_print']['executable_sha256'] == current.helper_hash,
                'worker_configuration_changed')
        require(worker['lan_print']['root'] == str(app), 'worker_configuration_changed')
        worker['lan_print'].update(executable=str(new_helper), executable_sha256=new.helper_hash, root=str(destination))
        worker.pop('camera_h264_qualified_sha256', None)
        if getattr(new, 'camera_h264_qualified_sha256', None) is not None: worker['camera_h264_qualified_sha256'] = new.helper_hash
        worker_after = canonical(worker)
        manifest['runtime_sha256'] = new.manifest_hash
        manifest['app'] = str(destination)
        del manifest['files'][str(helper)]
        manifest['files'][str(new_helper)] = {'sha256': new.helper_hash, 'private': False}
        manifest['files'][str(worker_path)] = {'sha256': digest(worker_after), 'private': True}
        manifest_after = canonical(manifest)
        intent_path = self.private/'setup-intent.json'; intent_raw = read_private(intent_path); intent = json.loads(intent_raw)
        require(intent['app'] == str(app) and intent['runtime_sha256'] == current.manifest_hash, 'native_intent_changed')
        intent.update(app=str(destination), runtime_sha256=new.manifest_hash)
        context_path = self.private/'Studio Companion Setup.json'; context_raw = read_private(context_path); context = json.loads(context_raw)
        require(context['manifest'] == {'path': str(manifest_path), 'sha256': digest(manifest_raw)} and
                context['worker'] == {'path': str(worker_path), 'sha256': digest(worker_raw)} and
                context['helper'] == {'path': str(helper), 'sha256': current.helper_hash}, 'native_context_changed')
        context['manifest']['sha256'] = digest(manifest_after); context['worker']['sha256'] = digest(worker_after)
        context['helper'].update(path=str(new_helper), sha256=new.helper_hash)
        records = {str(worker_path): (worker_raw, worker_after), str(manifest_path): (manifest_raw, manifest_after),
                   str(intent_path): (intent_raw, canonical(intent)), str(context_path): (context_raw, canonical(context))}
        if destination != app:
            identity_path = self.private/'identity-intent.json'
            identity_raw = read_private(identity_path)
            enrollment = json.loads(identity_raw)
            require(enrollment.get('app') == str(app), 'setup_identity_changed')
            enrollment['app'] = str(destination)
            records[str(identity_path)] = (identity_raw, canonical(enrollment))
            revised = service_definitions(self.root, new_helper, new_source)
            for label, definition in revised.items():
                path = self.launch_agents/(label + '.plist')
                updated = plistlib.dumps(definition, sort_keys=True)
                if label in add_agents:
                    add_agents[label] = updated.hex()
                else:
                    records[str(path)] = (plistlib.dumps(definitions[label], sort_keys=True), updated)
        health = health_probes(manifest, self.private, connector_must_be_ready=True)
        plan = {'schema_version': 1, 'operation': 'update', 'add_agents': add_agents, 'app': str(app), 'candidate': str(candidate),
                'previous_runtime_sha256': current.manifest_hash, 'candidate_runtime_sha256': new.manifest_hash,
                'previous_helper_sha256': current.helper_hash, 'candidate_helper_sha256': new.helper_hash,
                'previous_build': before['build_id'], 'candidate_build': after['build_id'],
                'previous_version': before['version'], 'candidate_version': after['version'], 'health': health,
                'records': {path: {'before': old.hex(), 'after': new_raw.hex()} for path, (old, new_raw) in records.items()}}
        if destination != app:
            plan['destination_app'] = str(destination)
        if install:
            plan['customer_install'] = {'installed': installed, 'offered': offered}
        return plan, digest(canonical(plan))

    def _write(self, journal, phase): self.transaction.write(journal, phase)

    @contextmanager
    def _install_idle(self, plan, *, lock=False, applying=False, own_processes=(), fence=None, unattended=False):
        """Review is read-only. Apply additionally fences submissions until the old services stop."""
        with ExitStack() as stack:
            try:
                terminal = plan.get('primary_terminal', 0.0)
                require(type(terminal) in (int, float) and 0 <= terminal <= time.time() + 5, 'update_activity_unavailable')
                if applying:
                    # The cached status handler uses the controller ledger. Finish the
                    # local GET before fencing new writes for the final stop.
                    require(plan['health'][LABEL]['config'] == str(self.private/'controller.json'), 'update_activity_unavailable')
                    status = self.activity(plan)
                    check_cached_status(status, plan, self.private)
                    main = status['printer']
                    terminal = (datetime.fromisoformat(main['observed_at'].replace('Z', '+00:00')).timestamp()
                                if main else 0.0)
                if fence is not None:
                    # Preserve admission through restart, health and any rollback. The
                    # SQLite locks below must be released before starting the services.
                    fence.enter_context(update_activity(self.private, exclusive=True))
                    fence.enter_context(pairing_fence(self.private))
                state = self.root/'state'
                info = state.lstat()
                require(state.resolve(strict=True) == state and stat.S_ISDIR(info.st_mode)
                        and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
                        'update_activity_unavailable')
                for name, table in (('jobs', 'jobs'), ('lan-prints', 'lan_print_jobs'),
                                    ('printer-storage', 'printer_storage_operations'), ('bridge-prints', 'bridge_print_jobs'),
                                    ('artifact-transfers', 'artifact_transfers')):
                    path = state/(name + '.sqlite3')
                    if name in ('jobs', 'lan-prints') or os.path.lexists(path):
                        check_activity_database(stack, path, table, lock=lock,
                                                primary_observed=terminal if unattended and name == 'lan-prints' else None)
                for child in state.glob('printer-*'):
                    if not re.fullmatch(r'printer-[0-9a-f]{64}', child.name):
                        continue
                    info = child.lstat()
                    require(child.resolve(strict=True) == child and stat.S_ISDIR(info.st_mode)
                            and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
                            'update_activity_unavailable')
                    for name, table in (('lan-prints', 'lan_print_jobs'), ('printer-storage', 'printer_storage_operations')):
                        check_activity_database(stack, child/(name + '.sqlite3'), table, lock=lock,
                                                require_terminal=(applying or unattended) and name == 'lan-prints')
                require(not any(state.rglob('.incoming-*')), 'update_busy')
                pids = {label: self.services.pid(label) for label in LABELS}
                if unattended and not applying:
                    require(pids[LABEL] is None, 'update_busy')
                if pids[REMOTE_LABEL] is not None:
                    relay = json.loads(read_private(self.private/'connector-health.json', 8192))
                    require(type(relay) is dict and relay.get('build_id') == plan['previous_build']
                            and type(relay.get('updated')) in (int, float) and 0 <= time.time() - relay['updated'] <= 45
                            and type(relay.get('streams', 0)) is int and relay.get('streams', 0) >= 0,
                            'update_activity_unavailable')
                    require(not relay.get('streams'), 'update_busy')
                require(not self.others(Path(plan['app']), [pid for pid in pids.values() if pid is not None] + list(own_processes)),
                        'companion_window_open')
            except SetupError as error:
                if str(error) in ('companion_window_open', 'update_busy', 'update_printer_confirmation_required'): raise
                raise SetupError('update_activity_unavailable') from None
            except (OSError, sqlite3.Error, ValueError, KeyError, TypeError, OverflowError, http.client.HTTPException,
                    subprocess.SubprocessError):
                raise SetupError('update_activity_unavailable') from None
            yield terminal

    @staticmethod
    def _install_reply(plan, seal, status):
        metadata = plan['customer_install']
        return {'status': status, 'plan_sha256': seal, 'installed_build': metadata['installed']['number'],
                'new_build': metadata['offered']['number'], 'printer_actions': 0}

    def inspect_install(self, candidate):
        # No lockfile, journal mutation, archive creation or service operation on review.
        self.transaction.require_closed()
        plan, seal = self.inspect(candidate, install=True)
        work = Path(plan['app']).parent/WORK
        if os.path.lexists(work):
            require(self.staging_claim.exists(), 'recovery_required')
            claim = json.loads(read_private(self.staging_claim))
            require(claim['app'] == plan['app'] and claim['staging']['id'] == directory_id(work)
                    and not os.path.lexists(work/'previous'/Path(plan['app']).name), 'recovery_required')
        with self._install_idle(plan):
            return self._install_reply(plan, seal, 'reviewed')

    def apply_install(self, candidate, expected_plan):
        require(type(expected_plan) is str and re.fullmatch(r'[0-9a-f]{64}', expected_plan), 'reviewed_plan_required')
        with self.transaction.exclusive(), termination_deferred():
            return self._apply(candidate, expected_plan, install=True)

    def _archive_install(self, journal):
        """Move the private rollback tree intact on the same volume. Never replace an existing backup."""
        app = Path(journal['app'])
        work, _, previous, _ = self._places(app)
        try:
            info = work.lstat()
            require(work.resolve(strict=True) == work and stat.S_ISDIR(info.st_mode)
                    and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700
                    and previous.resolve(strict=True) == previous, 'backup_unavailable')
            saved, active = self.runtime(previous), self.runtime(app)
            for item, side, key in ((saved, 'previous', 'installed'), (active, 'candidate', 'offered')):
                require(item.manifest_hash == journal[side+'_runtime_sha256']
                        and item.helper_hash == journal[side+'_helper_sha256']
                        and install_metadata(item) == journal['customer_install'][key], 'backup_unavailable')
            directory = Path(tempfile.mkdtemp(prefix='.polyform-companion-backup-', dir=app.parent))
            require(directory.stat().st_dev == info.st_dev, 'backup_unavailable')
            os.rename(work, directory/'rollback')
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            # Committed, with the old copy still in WORK. An explicit recover
            # can finish archiving it without installing the update again.
            raise SetupError('backup_unavailable') from None

    def _places(self, app):
        work = app.parent/WORK
        return work, work/'new'/app.name, work/'previous'/app.name, work/'failed'/app.name

    def _claim_staging(self, journal):
        # Build 30 rolls back every open update.json and assumes WORK belongs
        # to it. Keep both untouched during copying, verification and idle checks.
        app = Path(journal['app'])
        temporary = app.parent/('.polyform-companion-stage-' + uuid.uuid4().hex)
        temporary.mkdir(mode=0o700)
        journal['staging'] = {'name': temporary.name, 'id': directory_id(temporary)}
        receipt = {key: journal[key] for key in ('app', 'previous_runtime_sha256', 'staging')}
        write_once(self.staging_claim, canonical(receipt))
        self.fault('staging')
        return temporary

    def _clear_staging(self, journal):
        """A staging receipt can own only one directory, even across the exclusive rename."""
        app = Path(journal['app'])
        claim = journal['staging']
        require(re.fullmatch(r'\.polyform-companion-stage-[0-9a-f]{32}', claim['name']), 'recovery_blocked')
        path = app.parent/claim['name']
        if not os.path.lexists(path):
            path = app.parent/WORK
        if os.path.lexists(path):
            require(directory_id(path) == claim['id'] and not os.path.lexists(path/'previous'/app.name)
                    and self.runtime(app).manifest_hash == journal['previous_runtime_sha256'], 'recovery_blocked')
            shutil.rmtree(path)
        if os.path.lexists(self.staging_claim):
            require(json.loads(read_private(self.staging_claim))['staging'] == claim, 'recovery_blocked')
            self.staging_claim.unlink()

    def _recover_staging(self):
        if not os.path.lexists(self.staging_claim):
            return False
        receipt = json.loads(read_private(self.staging_claim))
        pending = self.transaction.open_journal()
        if pending is not None:
            # The prepared journal now owns the complete tree. A crash before
            # removing its redundant receipt must never discard the backup.
            require(pending.get('staging') == receipt['staging'] and pending['app'] == receipt['app'], 'recovery_blocked')
            self.staging_claim.unlink()
            return False
        self._clear_staging(receipt)
        require(not os.path.lexists(Path(receipt['app']).parent/WORK), 'recovery_blocked')
        return True

    def _undo_exchange(self, journal):
        app = Path(journal['app'])
        work, staged, previous, _ = self._places(app)
        pair = journal['exchange']
        if 'staging' in journal:
            require(directory_id(work) == journal['staging']['id'], 'recovery_blocked')
        active = directory_id(app)
        if active == pair['after']:
            # Keep the backup out of the old updater's previous/ slot before
            # restoring build 30. On either side of the exchange the installed
            # program can recover without mistaking the candidate for a backup.
            if os.path.lexists(previous):
                require(directory_id(previous) == pair['before'], 'recovery_blocked')
                atomic_rename(previous, staged)
            require(directory_id(staged) == pair['before'] and
                    self.runtime(staged).manifest_hash == journal['previous_runtime_sha256'], 'rollback_payload_changed')
            atomic_rename(staged, app, swap=True)
        require(directory_id(app) == pair['before'] and directory_id(staged) == pair['after']
                and not os.path.lexists(previous), 'recovery_blocked')

    def _undo_swap(self, journal):
        app = Path(journal['app']); work, staged, previous, failed = self._places(app)
        if 'exchange' in journal:
            self._undo_exchange(journal)
        elif previous.exists():
            # The app was moved away: whatever stands in its place is the candidate.
            destination = Path(journal.get('destination_app', app))
            preplaced = destination == Path(journal['candidate'])
            if not preplaced and destination.exists():
                # A racing file at the new name belongs to its creator.
                stat = destination.lstat()
                ours = destination == app or [stat.st_dev, stat.st_ino] == journal.get('staged_identity')
                if ours:
                    require(not failed.exists(), 'recovery_blocked')
                    failed.parent.mkdir(mode=0o700, exist_ok=True)
                    os.rename(destination, failed)
            require(not os.path.lexists(app), 'recovery_blocked')
            os.rename(previous, app)
        require(self.runtime(app).manifest_hash == journal['previous_runtime_sha256'], 'rollback_payload_changed')
        # A night agent this update added goes again; one that was there stays.
        for label, raw in journal.get('add_agents', {}).items():
            path = self.launch_agents/(label + '.plist')
            remove = getattr(self.services, 'remove_agent', None)
            if remove is not None: remove(label)
            if path.exists() and not path.is_symlink() and FreshInstaller._agent_bytes(path) == bytes.fromhex(raw): path.unlink()

    def _pairings(self):
        return {p.name: read_private(p).hex() for p in self.private.iterdir() if pairing_record(p.name)}

    def _restore_pairings(self, journal):
        from .companion_update import atomic
        for name, value in journal.get('pairings', {}).items():
            require(pairing_record(name), 'rollback_payload_changed')
            path = self.private/name
            if not os.path.lexists(path) or read_private(path).hex() != value:
                atomic(path, bytes.fromhex(value))

    def _restore(self, journal, *, continuous=False):
        # A resumed rollback can no longer attribute writes to the failed
        # candidate. Never overwrite a pairing made while the updater was gone.
        if 'pairings' in journal and not continuous:
            require(self._pairings() == journal['pairings'], 'foreign_pairings_changed')
        app = Path(journal['app']); work = self._places(app)[0]
        night = self.launch_agents/(UPDATE_LABEL + '.plist')
        reload_night = 'destination_app' in journal and str(night) in journal['records']
        if reload_night:
            self.services.remove_agent(UPDATE_LABEL)
        def restore_night():
            if continuous: self._restore_pairings(journal)
            if reload_night:
                self.services.start(UPDATE_LABEL, night)
        self.transaction.restore(journal, undo=self._undo_swap, after_records=restore_night)
        if 'staging' in journal:
            self._clear_staging(journal)
        else:
            shutil.rmtree(work, ignore_errors=True)

    def recover(self, *, own_processes=()):
        with self.transaction.exclusive():
            return self._recover(own_processes=own_processes)

    def _recover(self, *, own_processes=()):
        if self._recover_staging(): return 'rolled_back'
        if not self.journal.exists(): return 'no_transaction'
        journal = json.loads(read_private(self.journal, 1 << 26))
        if journal['phase'] == 'rolled_back' and 'staging' in journal:
            self._clear_staging(journal)
            return 'rolled_back'
        if journal['phase'] == 'committed' and 'customer_install' in journal and os.path.lexists(Path(journal['app']).parent/WORK):
            self._archive_install(journal)
        if journal['phase'] in ('committed', 'rolled_back'): return journal['phase']
        if operation_of(journal) == 'update':
            with ExitStack() as fence:
                if 'customer_install' in journal:
                    # A restarted controller may have accepted fresh work. A
                    # surviving relay alone cannot answer a controller GET.
                    current = self._build(self.runtime(Path(journal['app'])))['build_id']
                    require(current in (journal['previous_build'], journal['candidate_build']), 'recovery_required')
                    health = dict(journal, previous_build=current)
                    controller_running = self.services.pid(LABEL) is not None
                    with self._install_idle(health, applying=controller_running, fence=fence,
                                            own_processes=own_processes, unattended=True): pass
                else:
                    fence.enter_context(update_activity(self.private, exclusive=True))
                    fence.enter_context(pairing_fence(self.private))
                self._restore(journal)
        else:
            self.transaction.restore(journal)
        return 'rolled_back'

    def _add_agents(self, journal):
        for label, raw in journal.get('add_agents', {}).items():
            path = self.launch_agents/(label + '.plist')
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
            with os.fdopen(fd, 'wb') as stream: stream.write(bytes.fromhex(raw)); stream.flush(); os.fsync(stream.fileno())
            add = getattr(self.services, 'add_agent', None)
            if add is not None: add(label, path)

    def apply(self, candidate, expected_plan, previous_out=None, *, own_processes=()):
        with self.transaction.exclusive():
            return self._apply(candidate, expected_plan, previous_out, own_processes=own_processes)

    def _apply(self, candidate, expected_plan, previous_out=None, *, own_processes=(), install=False,
               verify_copy=None, allowed=None, admission=None):
        self.transaction.require_closed()
        self._recover_staging()
        plan, seal = self.inspect(candidate, install=install); require(seal == expected_plan, 'plan_changed')
        app = Path(plan['app']); work, staged, previous, failed = self._places(app)
        require(not work.exists() and not work.is_symlink(), 'recovery_required')
        if previous_out is not None:
            previous_out = Path(previous_out)
            require(previous_out.is_absolute() and not previous_out.exists() and previous_out.parent.is_dir() and
                    previous_out.suffix == '.app', 'previous_destination_invalid')
        services = [pid for pid in map(self.services.pid, LABELS) if pid is not None]
        require(not self.others(app, services + list(own_processes)), 'companion_window_open')
        # Customer, command-line and unattended updates share the same checks.
        with self._install_idle(plan, applying=True, own_processes=own_processes, unattended=allowed is not None): pass
        journal = dict(plan)
        if install:
            manifest = json.loads(read_private(self.private/'installation.json'))
            journal['rollback_health'] = health_probes(manifest, self.private,
                connector_must_be_ready=connector_ready(self.private, plan['previous_build']))
            staging = self._claim_staging(journal)
        else:
            staging = work
            staging.mkdir(mode=0o700)
        source = staging/'new'/app.name
        try:
            source.parent.mkdir(mode=0o700)
            (staging/'previous').mkdir(mode=0o700)
            self.copy(candidate, source)
            if verify_copy is not None:
                verify_copy(source)
            copied = self.runtime(source)
            require(copied.manifest_hash == plan['candidate_runtime_sha256'] and copied.helper_hash == plan['candidate_helper_sha256'],
                    'candidate_copy_changed')
            if install:
                require(install_metadata(copied) == plan['customer_install']['offered'], 'candidate_copy_changed')
            require(self.inspect(candidate, install=install)[1] == seal, 'plan_changed')
            destination = Path(plan.get('destination_app', app))
            if destination == app:
                journal['exchange'] = {'before': directory_id(app), 'after': directory_id(source)}
            else:
                journal['staged_identity'] = directory_id(source)
            ready = connector_ready(self.private, plan['previous_build'])
            manifest = json.loads(read_private(self.private/'installation.json'))
            journal['connector_ready_before'] = ready
            journal['health'] = health_probes(manifest, self.private, connector_must_be_ready=ready)
            if install:
                # Build 30 can resume a failed bootstrap from this same journal.
                journal['rollback_health'] = dict(journal['health'])
                if not ready:
                    journal['health'][REMOTE_LABEL] = {'kind': 'connector_build', 'path': str(self.private/'connector-health.json')}
        except BaseException:
            if install:
                self._clear_staging(journal)
            else:
                shutil.rmtree(work, ignore_errors=True)
            raise
        fence = ExitStack()
        try:
            with self._install_idle(plan, lock=True, applying=True, own_processes=own_processes, fence=fence,
                                    unattended=allowed is not None) as terminal:
                if install:
                    # A dead controller cannot provide a fresh report on rollback.
                    # Only past receipts predating this observation can be cleared.
                    journal['primary_terminal'] = terminal
                if admission is not None:
                    fence.enter_context(admission())
                if allowed is not None:
                    require(allowed(), 'automatic_disabled')
                if install:
                    require(directory_id(staging) == journal['staging']['id'], 'recovery_blocked')
                    atomic_rename(staging, work)
                self._write(journal, 'prepared')
                if install:
                    self.staging_claim.unlink()
                self._write(journal, 'stopping')
                self.transaction.stop_services()
                if install:
                    # Build 30 can still finish a roster write while shutting down.
                    journal['pairings'] = self._pairings()
                    self._write(journal, 'stopped')
            night = self.launch_agents/(UPDATE_LABEL + '.plist')
            reload_night = destination != app and str(night) in plan['records']
            if reload_night:
                self.services.remove_agent(UPDATE_LABEL)
            if destination == app:
                require(directory_id(app) == journal['exchange']['before'] and
                        directory_id(staged) == journal['exchange']['after'], 'update_directory_changed')
                atomic_rename(staged, app, swap=True)
                self._write(journal, 'exchanged')
                atomic_rename(staged, previous)
                self._write(journal, 'moved')
            else:
                os.rename(app, previous)
                self._write(journal, 'moved')
                if destination != Path(plan['candidate']):
                    atomic_rename(staged, destination)
                else:
                    occupied = self.runtime(destination)
                    require(occupied.manifest_hash == plan['candidate_runtime_sha256'] and
                            occupied.helper_hash == plan['candidate_helper_sha256'], 'candidate_copy_changed')
            self.transaction.write_records(plan['records'], 'after')
            self._write(journal, 'switched')
            self.transaction.start_services()
            self._add_agents(journal)
            if reload_night:
                self.services.start(UPDATE_LABEL, night)
            self._write(journal, 'health_check')
            require(self.services.healthy({label: plan['candidate_build'] for label in LABELS}, journal['health']), 'candidate_health_failed')
            if install:
                require(self._pairings() == journal['pairings'], 'pairing_records_changed')
            self._write(journal, 'committed')
        except BaseException:
            if install and 'phase' not in journal:
                self._clear_staging(journal)
                raise
            if 'phase' not in journal:
                shutil.rmtree(work, ignore_errors=True)
                raise
            try:
                self._restore(journal, continuous=True)
            except (OSError, ValueError, KeyError, subprocess.SubprocessError):
                if install: raise SetupError('rollback_incomplete') from None
                raise
            raise SetupError('update_failed_previous_restored') from None
        finally:
            fence.close()
        if install:
            self._archive_install(journal)
            return self._install_reply(plan, seal, 'committed')
        kept = previous
        try:
            if previous_out is not None: shutil.move(str(previous), str(previous_out)); kept = previous_out; shutil.rmtree(work, ignore_errors=True)
        except OSError: pass
        return {'status': 'committed', 'previous_app': str(kept), 'previous_build': plan['previous_build'], 'candidate_build': plan['candidate_build']}

    def night(self, candidate, *, now=datetime.now, busy=lambda app: False, own_processes=(),
              verify_copy=None, allowed=None, admission=None):
        """The night agent: install a staged update by itself, or leave everything as it is.

        Returns a short status; the outcome is also kept in private/update-status.json
        so the window and the iPad can say "needs an update" after repeated failures.
        """
        hour = now().hour
        if not NIGHT_HOURS[0] <= hour < NIGHT_HOURS[1]: return self._status('outside_night')
        try:
            with self.transaction.exclusive():
                if allowed is not None and not allowed():
                    return self._status('disabled', persist=False)
                return self._night(candidate, busy=busy, own_processes=own_processes,
                                   verify_copy=verify_copy, allowed=allowed, admission=admission)
        except SetupError as error:
            if str(error) == 'transaction_busy':
                return self._status('busy', persist=False)
            if str(error) in ('update_busy', 'update_printer_confirmation_required', 'update_activity_unavailable'):
                return self._status('busy')
            if str(error) in ('backup_unavailable', 'rollback_incomplete', 'recovery_required', 'foreign_pairings_changed', 'recovery_blocked'):
                return self._status('recovery', failed=True)
            raise

    def _night(self, candidate, *, busy, own_processes, verify_copy, allowed, admission):
        if self._recover_staging():
            return self._status('recovered')
        journal = self.transaction.open_journal()
        if journal is not None:
            # The installed records can be mid-swap; the journal owns the app path.
            app = Path(journal['app'])
            if busy(app): return self._status('busy')
            services = [pid for pid in map(self.services.pid, LABELS) if pid is not None]
            if self.others(app, services + list(own_processes)): return self._status('window_open')
            # An old migration journal can name this very agent for removal.
            # Only an explicit foreground repair may unload the running agent.
            if own_processes and (UPDATE_LABEL in journal.get('add_agents', {}) or 'destination_app' in journal
                                  or operation_of(journal) != 'update'):
                return self._status('recovery', failed=True, reason='recovery_required')
            self._recover(own_processes=own_processes)
            return self._status('recovered')
        if self.journal.exists():
            self._recover()  # Finish a committed but interrupted backup, without stopping services.
        if candidate is None: return self._status('no_update')
        candidate = Path(candidate)
        if not candidate.exists(): return self._status('no_update')
        manifest = json.loads(read_private(self.private/'installation.json'))
        app = Path(manifest['app'])
        if busy(app): return self._status('busy')
        try:
            plan, seal = self.inspect(candidate, install=True)
            require(not own_processes or UPDATE_LABEL not in plan['add_agents'], 'service_definition_changed')
        except SetupError as error:
            if str(error) == 'already_installed': return self._status('up_to_date')
            return self._status('refused', failed=True, reason=str(error))
        try:
            with termination_deferred():
                self._apply(candidate, seal, install=True, own_processes=own_processes,
                            verify_copy=verify_copy, allowed=allowed, admission=admission)
        except SetupError as error:
            reason = str(error)
            if reason == 'companion_window_open': return self._status('window_open')
            if reason in ('update_busy', 'update_printer_confirmation_required', 'update_activity_unavailable'):
                return self._status('busy')
            if reason in ('backup_unavailable', 'rollback_incomplete', 'recovery_required', 'foreign_pairings_changed', 'recovery_blocked'):
                return self._status('recovery', failed=True, reason=reason)
            if reason == 'automatic_disabled': return self._status('disabled', persist=False)
            return self._status('rolled_back' if reason == 'update_failed_previous_restored' else 'refused', failed=True, reason=reason)
        return self._status('installed', build=plan['candidate_build'])

    def _status(self, outcome, *, failed=False, reason=None, build=None, persist=True):
        path = self.private/STATUS
        try: previous = json.loads(read_private(path, 4096))
        except (OSError, ValueError, SetupError): previous = {}
        failures = (previous.get('failures', 0) + 1) if failed else (0 if outcome == 'installed' else previous.get('failures', 0))
        value = {'schema_version': 1, 'outcome': outcome, 'failures': failures, 'updated': int(time.time())}
        if reason is not None: value['reason'] = reason
        if build is not None: value['build'] = build
        if not persist or outcome in ('outside_night',): return value
        from .companion_update import atomic
        atomic(path, canonical(value))
        return value


def relay_stream_active(private):
    """The connector reports a relay stream in use (an iPad away from home is using the Mac)."""
    try: value = json.loads(read_private(Path(private)/'connector-health.json', 8192))
    except (OSError, ValueError, SetupError): return False
    return type(value.get('streams')) is int and value['streams'] > 0 and 0 <= time.time() - value.get('updated', 0) <= 45


def main():
    import pwd
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('inspect', 'apply', 'recover', 'night', 'inspect-install', 'apply-install'))
    parser.add_argument('--candidate', type=Path); parser.add_argument('--expected-plan'); parser.add_argument('--previous-out', type=Path)
    args = parser.parse_args()
    try:
        updater = FreshUpdater(home/'Library/Application Support/Polyform Studio Companion', home/'Library/LaunchAgents',
                               FreshServices(), legacy=legacy_paths(home))
        if args.action in ('inspect-install', 'apply-install'):
            require(args.candidate is not None and args.previous_out is None, 'candidate_required')
            reply = (updater.inspect_install(args.candidate) if args.action == 'inspect-install'
                     else updater.apply_install(args.candidate, args.expected_plan))
            print(json.dumps(reply))
        elif args.action == 'inspect':
            require(args.candidate is not None, 'candidate_required'); plan, seal = updater.inspect(args.candidate)
            print(json.dumps({'plan_sha256': seal, 'previous_build': plan['previous_build'], 'candidate_build': plan['candidate_build'],
                              'previous_version': plan['previous_version'], 'candidate_version': plan['candidate_version'],
                              'records': len(plan['records']), 'service_changes': False, 'printer_actions': 0}))
        elif args.action == 'apply':
            require(args.candidate is not None and args.expected_plan is not None, 'reviewed_plan_required')
            print(json.dumps({**updater.apply(args.candidate, args.expected_plan, args.previous_out), 'printer_actions': 0}))
        elif args.action == 'night':
            # Legacy builds invoked the staged copy with --candidate. That copy
            # is never permitted to bypass the installed app or its switch.
            from .mac_update import run_installed
            require(args.candidate is None, 'installed_updater_required')
            print(json.dumps(run_installed(updater, 'night')))
        else: print(json.dumps({'status': updater.recover(own_processes=(os.getpid(), os.getppid())), 'printer_actions': 0}))
    except SetupError as error:
        code = str(error)
        if args.action in ('inspect-install', 'apply-install') and not re.fullmatch('[a-z0-9_]{1,80}', code):
            code = 'update_incomplete'
        print(json.dumps({'status': 'failed', 'error': code, 'printer_actions': 0})); return 1
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        print(json.dumps({'status': 'failed', 'error': 'update_incomplete', 'printer_actions': 0})); return 1
    return 0


if __name__ == '__main__': raise SystemExit(main())
