"""User-session bootstrap for the sealed guardian, never a printer operator.

The system/Xcode Python launcher works in launchd's startup context; it starts
the modern TLS runtime as its child. Stopping this bootstrap signals only that
owned guardian. A guardian never signals its adopted or spawned server.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import threading


def checked_file(value, *, digest=None):
    path = Path(value)
    if not path.is_absolute() or path.resolve(strict=True) != path:
        raise ValueError('unsafe_bootstrap_input')
    info = path.stat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
        raise ValueError('unsafe_bootstrap_input')
    if digest is not None and hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError('bootstrap_source_changed')
    return path


def launch(interpreter, guardian, manifest, guardian_sha256):
    interpreter = checked_file(interpreter)
    guardian = checked_file(guardian, digest=guardian_sha256)
    manifest = checked_file(manifest)
    if manifest.stat().st_mode & 0o777 != 0o600:
        raise ValueError('unsafe_bootstrap_manifest')
    stopping = threading.Event()
    child = None

    def stop(_number, _frame):
        stopping.set()
        if child is not None and child.poll() is None:
            child.terminate()

    previous = {number: signal.signal(number, stop) for number in (signal.SIGTERM, signal.SIGINT)}
    try:
        environment = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LC_ALL': 'C', 'PYTHONDONTWRITEBYTECODE': '1'}
        # Isolated Python ignores PYTHON* variables, including the bytecode guard.
        child = subprocess.Popen([str(interpreter), '-I', '-B', str(guardian), '--manifest', str(manifest)],
            stdin=subprocess.DEVNULL, env=environment, close_fds=True, start_new_session=True)
        if stopping.is_set():
            child.terminate()
        while True:
            try:
                result = child.wait(timeout=0.25)
                return 0 if stopping.is_set() else result
            except subprocess.TimeoutExpired:
                pass
    finally:
        # No group signal, no service PID file, no kill of an adopted server.
        for number, handler in previous.items():
            signal.signal(number, handler)


def main():
    parser = argparse.ArgumentParser(description='Start only the sealed local controller guardian.')
    for option in ('interpreter', 'guardian', 'manifest', 'guardian-sha256'):
        parser.add_argument('--' + option, required=True)
    args = parser.parse_args()
    try:
        return launch(args.interpreter, args.guardian, args.manifest, args.guardian_sha256)
    except (OSError, ValueError):
        print(json.dumps({'event': 'host_bootstrap_failed', 'code': 'sealed_runtime_unavailable'}), flush=True)
        return 2


if __name__ == '__main__':
    raise SystemExit(main())
