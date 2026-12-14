"""One journaled change to the sealed records of a fresh Companion, with rollback.

An app update (fresh_update), a printer switch, a "sign out all iPads" and a
relay reroute (fresh_install retarget/reroute) all change sealed private
records while both services are stopped. They share this core:

    prepared -> stopping (both services stopped) -> switched (the "after" bytes
    written) -> health_check -> committed

and on any failure, _restore: stop, put the "before" bytes back, start, check
health, rolled_back. The journal is private/update.json, so `fresh_update
recover` finishes any of them after a crash, and a second change is refused
while one is still open. `operation` says which kind it was (a journal written
before this field existed is an app update).

Health is checked with the probe set the change needs (review relay #9): a
change at home never depends on the relay being up. The controller must answer
for the same build; the relay connector only has to be running unless the plan
says it must also be ready.

A SIGTERM while the journal is open waits until it is final (committed or
rolled back). The window ends an installer call that runs past its deadline
with SIGTERM, and Python's default action would stop the process between
"stopping" and the restore: both services booted out, the journal left open
until the window is opened again. Every step inside has its own bound (launchctl
timeouts, the stop, start and health waits), so the wait is finite.
"""
from contextlib import contextmanager
import errno
import fcntl
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import signal
import ssl
import stat
import subprocess
import threading
import time
from .companion_update import LaunchAgentServices, atomic
from .fresh_install import (LABEL, REMOTE_LABEL, UPDATE_LABEL, FreshInstaller, SetupError, canonical, digest, read_private, require)

LABELS = (LABEL, REMOTE_LABEL)
OPERATIONS = ('update', 'retarget', 'reroute')
JOURNAL = 'update.json'
LOCK = 'update.lock'
FINAL = ('committed', 'rolled_back')


@contextmanager
def update_activity(private, *, exclusive=False):
    """One shared lease per request or tunnel. A swap must drain every lease first."""
    private = Path(private)
    require(private.resolve(strict=True) == private, 'update_activity_unavailable')
    parent = private.lstat()
    require(stat.S_ISDIR(parent.st_mode) and parent.st_uid == os.geteuid()
            and stat.S_IMODE(parent.st_mode) == 0o700, 'update_activity_unavailable')
    fd = os.open(private/'update-activity.lock',
                 os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1
                and stat.S_IMODE(info.st_mode) == 0o600, 'update_activity_unavailable')
        try:
            fcntl.flock(fd, (fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH) | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SetupError('update_busy') from None
        yield
    finally:
        os.close(fd)


@contextmanager
def pairing_fence(private):
    """The native pairing history and extra-printer editors lock this directory."""
    fd = os.open(private, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SetupError('update_busy') from None
        yield
    finally:
        os.close(fd)


class FreshServices(LaunchAgentServices):
    """launchd, plus health as this layout reports it: the app's executable is the
    service and the Python process that answers is its child."""
    def registered(self, label):
        return subprocess.run(['/bin/launchctl', 'print', self.domain + '/' + label], capture_output=True, timeout=5).returncode == 0

    def pid(self, label):
        status = subprocess.run(['/bin/launchctl', 'print', self.domain + '/' + label], capture_output=True, text=True, timeout=5)
        found = re.search(r'(?m)^\s*pid = ([0-9]+)\s*$', status.stdout) if status.returncode == 0 and 'state = running' in status.stdout else None
        return int(found[1]) if found else None

    def stop(self, label):
        if self.registered(label): super().stop(label)

    def wait_gone(self, seconds=40):
        deadline = time.monotonic() + seconds
        while any(self.registered(label) for label in LABELS):
            require(time.monotonic() < deadline, 'services_did_not_stop')
            time.sleep(0.2)

    def add_agent(self, label, path):
        # Only the night update agent is ever added or removed by a transaction.
        require(label == UPDATE_LABEL, 'invalid_label')
        if not self.registered(label):
            subprocess.run(['/bin/launchctl', 'bootstrap', self.domain, str(path)], check=True, timeout=15,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def remove_agent(self, label):
        require(label == UPDATE_LABEL, 'invalid_label')
        if self.registered(label):
            result = subprocess.run(['/bin/launchctl', 'bootout', self.domain + '/' + label], capture_output=True, timeout=15)
            require(result.returncode in (0, 3), 'service_stop_failed')

    def healthy(self, builds, probes, seconds=90):
        # Each service checks every bundled file before it answers; the relay then has to connect.
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            try:
                if all(self.probe(label, build, probes[label]) for label, build in builds.items()): return True
            except (OSError, ValueError, KeyError, subprocess.SubprocessError): pass
            time.sleep(1)
        return False

    def probe(self, label, build, probe):
        service = self.pid(label)
        if service is None: return False
        if probe['kind'] == 'process_running':
            # The relay may be down while the Mac is fixed at home: running is enough.
            return True
        if probe['kind'] in ('connector_file', 'connector_build'):
            value = json.loads(read_private(probe['path'], 8192))
            ready = value.get('ready')
            if not (value.get('build_id') == build and type(ready) is bool
                    and (ready or probe['kind'] == 'connector_build') and type(value.get('pid')) is int and
                    0 <= time.time() - value['updated'] <= 45): return False
            if value['pid'] == service: return True
            parent = subprocess.run(['/bin/ps', '-o', 'ppid=', '-p', str(value['pid'])], capture_output=True, text=True, timeout=5)
            return parent.returncode == 0 and parent.stdout.strip() == str(service)
        require(probe['kind'] == 'controller_https', 'invalid_health_probe')
        config = json.loads(read_private(probe['config'], 8192))
        # The Mac's own certificate is pinned by its exact bytes; no name or authority is consulted.
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT); context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.check_hostname = False; context.verify_mode = ssl.CERT_NONE
        connection = http.client.HTTPSConnection('127.0.0.1', probe['port'], timeout=5, context=context)
        try:
            connection.connect()
            if digest(connection.sock.getpeercert(binary_form=True)) != probe['certificate_sha256']: return False
            connection.request('GET', '/v1/health', headers={'Authorization': 'Bearer ' + config['bearer_token']})
            response = connection.getresponse(); raw = response.read(16385)
            if response.status != 200 or len(raw) > 16384: return False
            value = json.loads(raw)
            return (value.get('controller_id') == config['controller_id'] and value.get('ok') is True and
                    value.get('companion_build', {}).get('build_id') == build)
        finally: connection.close()


def connector_ready(private, build, now=time.time):
    """Whether the relay connector reported ready for this build within 45 s (read only)."""
    try:
        value = json.loads(read_private(Path(private)/'connector-health.json', 8192))
        return (value.get('build_id') == build and value.get('ready') is True and
                type(value.get('updated')) in (int, float) and 0 <= now() - value['updated'] <= 45)
    except (OSError, ValueError, KeyError, TypeError, SetupError):
        return False


def health_probes(manifest, private, *, connector_must_be_ready):
    """The probe set of §3.5: the controller always; the connector ready only when required."""
    connector = ({'kind': 'connector_file', 'path': str(Path(private)/'connector-health.json')} if connector_must_be_ready
                 else {'kind': 'process_running'})
    return {LABEL: {'kind': 'controller_https', 'config': manifest['config'], 'port': manifest['port'],
                    'certificate_sha256': manifest['certificate_pin']},
            REMOTE_LABEL: connector}


def operation_of(journal):
    return journal.get('operation', 'update')


class _Deferred:
    """The SIGTERM handler while a journal is open: count the request, keep going.

    A Python-level handler (not SIG_IGN), so launchctl, ps and openssl started
    meanwhile get the default disposition back when they exec.
    """
    def __init__(self): self.requests = 0
    def __call__(self, signum, frame): self.requests += 1


DEFERRED = _Deferred()


@contextmanager
def termination_deferred():
    """Hold SIGTERM until the journal is final; nested uses (run -> restore) share one hold."""
    if threading.current_thread() is not threading.main_thread() or signal.getsignal(signal.SIGTERM) is DEFERRED:
        yield; return
    previous = signal.getsignal(signal.SIGTERM)
    signal.signal(signal.SIGTERM, DEFERRED)
    try: yield
    finally: signal.signal(signal.SIGTERM, previous if previous is not None else signal.SIG_DFL)


class Transaction:
    """The shared journal / stop / write / start / health / restore core."""
    def __init__(self, private, launch_agents, services, *, fault=lambda phase: None):
        self.private, self.launch_agents, self.services, self.fault = Path(private), Path(launch_agents), services, fault
        self.journal_path = self.private/JOURNAL
        self._mutex = threading.RLock()
        self._lock_depth = 0

    @contextmanager
    def exclusive(self):
        """One planner/writer/recovery at a time; nested rollback shares its lock.

        Keep this separate file permanently: the journal is atomically replaced,
        so locking its inode would not exclude the next process.
        """
        require(self._mutex.acquire(blocking=False), 'transaction_busy')
        fd = None
        try:
            if self._lock_depth == 0:
                require(self.private.is_absolute() and self.private.resolve(strict=True) == self.private,
                        'setup_path_invalid')
                parent = self.private.lstat()
                require(stat.S_ISDIR(parent.st_mode) and parent.st_uid == os.geteuid() and
                        stat.S_IMODE(parent.st_mode) == 0o700, 'setup_directory_unavailable')
                fd = os.open(self.private/LOCK, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600)
                info = os.fstat(fd)
                require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1 and
                        stat.S_IMODE(info.st_mode) == 0o600, 'transaction_lock_changed')
                try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except OSError as error:
                    if error.errno in (errno.EACCES, errno.EAGAIN): raise SetupError('transaction_busy') from None
                    raise
            self._lock_depth += 1
            try: yield
            finally: self._lock_depth -= 1
        finally:
            try:
                if fd is not None: os.close(fd)
            finally:
                self._mutex.release()

    def open_journal(self):
        if not self.journal_path.exists(): return None
        journal = json.loads(read_private(self.journal_path, 1 << 26))
        return None if journal['phase'] in FINAL else journal

    def require_closed(self):
        require(self.open_journal() is None, 'recovery_required')

    def write(self, journal, phase):
        journal['phase'] = phase; atomic(self.journal_path, canonical(journal)); self.fault(phase)

    def stop_services(self):
        for label in reversed(LABELS): self.services.stop(label)
        self.services.wait_gone()

    def start_services(self):
        for label in LABELS: self.services.start(label, self.launch_agents/(label + '.plist'))

    def write_records(self, records, side):
        for path, change in records.items(): atomic(path, bytes.fromhex(change[side]))

    def run(self, journal, *, switch=lambda journal: None, restore=lambda journal: None):
        """Apply `journal['records']` (and `switch`, for an app swap) with rollback.

        `restore` undoes what `switch` did; it runs before the records are put back.
        """
        require(journal['operation'] in OPERATIONS, 'invalid_operation')
        with self.exclusive(), termination_deferred():
            self.require_closed()
            self.write(journal, 'prepared')
            try:
                self.write(journal, 'stopping')
                self.stop_services()
                switch(journal)
                self.write_records(journal['records'], 'after')
                self.write(journal, 'switched')
                self.start_services()
                self.write(journal, 'health_check')
                builds = {label: journal['candidate_build'] for label in LABELS}
                require(self.services.healthy(builds, journal['health']), 'candidate_health_failed')
                self.write(journal, 'committed')
            except BaseException:
                self.restore(journal, undo=restore)
                raise SetupError(('update' if journal['operation'] == 'update' else journal['operation']) + '_failed_previous_restored') from None

    def restore(self, journal, *, undo=lambda journal: None, after_records=lambda: None):
        # Also the path of `fresh_update recover`, which the window runs with a deadline too.
        with self.exclusive(), termination_deferred():
            self.write(journal, 'rolling_back')
            self.stop_services()
            undo(journal)
            agent_paths = {self.launch_agents/(label + '.plist') for label in (*LABELS, UPDATE_LABEL)}
            for path, change in journal['records'].items():
                raw = FreshInstaller._agent_bytes(Path(path)) if Path(path) in agent_paths else read_private(path, 1 << 26)
                require(raw.hex() in (change['before'], change['after']), 'foreign_configuration_changed')
                atomic(path, bytes.fromhex(change['before']))
            after_records()
            self.start_services()
            require(self.services.healthy({label: journal['previous_build'] for label in LABELS},
                                          journal.get('rollback_health', journal['health'])), 'rollback_health_failed')
            self.write(journal, 'rolled_back')


def remove_tree(path):
    shutil.rmtree(path, ignore_errors=True)


def pid_alive(pid):
    try: os.kill(pid, 0); return True
    except OSError: return False
