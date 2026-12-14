"""Installed Mac Companion update entry. Only the night agent can activate a download."""
import argparse
from contextlib import contextmanager
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import stat
import subprocess
import tempfile
import unicodedata
import zipfile
import zlib

from .fresh_install import KIND, legacy_paths, private_dir, read_private, require
from .fresh_transaction import FreshServices
from .fresh_update import (FreshUpdater, NIGHT_HOURS, STATUS, WORK, install_metadata, relay_stream_active)
from .update_feed import UpdateFeed

BUNDLE_ID = 'org.polyform.Studio.ControllerPrinterLink'
MAX_EXPANDED = 2 << 30
INVALID = 'update_archive_invalid'


def verify_distribution(app, team):
    """Use system verifiers exclusively. Reject development, ad hoc and non-notarized packages."""
    require(re.fullmatch('[A-Z0-9]{10}', team), 'release_owner_mismatch')
    requirement = (f'=anchor apple generic and identifier "{BUNDLE_ID}" and certificate leaf[subject.OU] = "{team}"'
                   ' and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
                   ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
    options = dict(check=True, timeout=120, stdin=subprocess.DEVNULL, capture_output=True,
                   env={'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LC_ALL': 'C'})
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', '--all-architectures',
                    '-R', requirement, str(app)], **options)
    verdict = subprocess.run(['/usr/sbin/spctl', '--assess', '--type', 'execute', '--ignore-cache',
                              '--no-cache', '--verbose=4', str(app)], **options)
    require(b'source=Notarized Developer ID' in verdict.stderr.splitlines(), 'notarization_required')


def unpack(update, directory):
    """Extract only the single ditto --norsrc --keepParent bundle. Never restore links or xattrs."""
    require(re.fullmatch(r'[1-9][0-9]{0,8}', update.build), INVALID)
    expected = f'Polyform Slicer Companion {update.build}.app'
    directory = private_dir(directory)
    require(update.archive.resolve(strict=True) == update.archive, INVALID)
    fd = os.open(update.archive, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1
                and stat.S_IMODE(info.st_mode) == 0o600 and 0 < info.st_size <= 512 << 20, INVALID)
        require(hashlib.file_digest(stream, 'sha256').hexdigest() == update.sha256, INVALID)
        stream.seek(0)
        with zipfile.ZipFile(stream) as archive:
            entries, size, seen = archive.infolist(), 0, set()
            require(0 < len(entries) <= 50000, INVALID)
            for entry in entries:
                name = entry.filename.removesuffix('/')
                parts = name.split('/')
                mode = entry.external_attr >> 16
                canonical = unicodedata.normalize('NFD', name).casefold()
                require(entry.orig_filename == entry.filename and parts[0] == expected
                        and (len(parts) > 1 or entry.is_dir()) and len(parts) <= 64
                        and not any(p in ('', '.', '..') for p in parts)
                        and not any(c in name for c in ('\\', ':', '\x00'))
                        and all(ord(c) >= 32 for c in name) and canonical not in seen
                        and not entry.flag_bits & 1 and entry.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                        and (stat.S_ISDIR(mode) and entry.file_size == 0 if entry.is_dir() else stat.S_ISREG(mode))
                        and not mode & 0o7000, INVALID)
                seen.add(canonical)
                size += entry.file_size
                require(size <= MAX_EXPANDED, INVALID)
            require(shutil.disk_usage(directory).free >= 2 * size + (32 << 20), 'update_space_required')
            for entry in entries:
                path = directory / entry.filename
                if entry.is_dir():
                    path.mkdir(parents=True, mode=0o700, exist_ok=True)
                    continue
                path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                with archive.open(entry) as source, path.open('xb') as target:
                    shutil.copyfileobj(source, target, length=256 << 10)
                    require(target.tell() == entry.file_size, INVALID)
                    os.fchmod(target.fileno(), 0o755 if entry.external_attr >> 16 & 0o111 else 0o644)
    return directory/expected


def _previous(private):
    try:
        value = json.loads(read_private(private/STATUS, 4096))
        if value.get('outcome') in ('installed', 'window_open', 'busy', 'refused', 'rolled_back', 'unavailable', 'recovery', 'current'):
            return value['outcome']
    except (OSError, ValueError, AttributeError):
        pass
    return 'settings'


def run_installed(updater, action, *, source=Path(__file__), now=datetime.now, verify=verify_distribution):
    """Resolve the build from the installed sealed runtime. No caller-provided app, URL or version."""
    private = updater.private
    manifest_path = private/'installation.json'
    raw = read_private(manifest_path)
    manifest = json.loads(raw)
    pending = updater.transaction.open_journal() if action == 'night' else None
    recovering = pending is not None and pending.get('operation') == 'update'
    app = Path(pending['app'] if recovering else manifest['app'])
    require(manifest.get('kind') == KIND and app.resolve(strict=True) == app
            and source.resolve(strict=True) == app/'Contents/Resources/FreshRuntime/source/controller/mac_update.py',
            'installed_updater_required')
    current = updater.runtime(app)
    if recovering:
        # Either side of an interrupted atomic exchange can be the installed
        # executable. Only admit the two exact sealed identities and records.
        records = pending['records'][str(manifest_path)]
        require(raw.hex() in (records['before'], records['after']) and
                any(current.manifest_hash == pending[side+'_runtime_sha256'] and
                    current.helper_hash == pending[side+'_helper_sha256'] for side in ('previous', 'candidate')),
                'runtime_file_changed')
    else:
        require(current.manifest_hash == manifest['runtime_sha256']
                and current.helper_hash == manifest['files'][str(current.helper)]['sha256'], 'runtime_file_changed')
    build = install_metadata(current)['number']
    root = private_dir(private/'updates')
    feed = UpdateFeed(root, 'macos-arm64', build)

    def reply(status, offered=None):
        return {'status': status, 'automatic': feed.automatic(), 'build': build,
                'offered': offered, 'printer_actions': 0}

    if action == 'settings':
        return reply(_previous(private) if feed.automatic() else 'settings')
    if action in ('enable', 'disable'):
        with updater.transaction.exclusive():
            enabled = action == 'enable'
            require(feed.set_automatic(enabled) and feed.automatic() == enabled, 'update_preference_unavailable')
        return reply('settings')

    require(action in ('night', 'check'), 'update_action_invalid')
    manual = action == 'check'

    def allowed():
        return feed.automatic() and NIGHT_HOURS[0] <= now().hour < NIGHT_HOURS[1]

    def night(candidate, verify_copy=None, admission=None):
        result = updater.night(candidate, now=now, busy=lambda _: relay_stream_active(private),
                               own_processes=(os.getpid(), os.getppid()), verify_copy=verify_copy, allowed=allowed,
                               admission=admission)
        return reply(result['outcome'])

    def result(status):
        if not manual and status != 'disabled':
            updater._status(status, failed=status in ('refused', 'unavailable'))
        return reply(status)

    if not manual:
        if not feed.automatic(): return reply('disabled')
        if not allowed(): return reply('outside_night')
        if pending is not None or os.path.lexists(updater.staging_claim) or os.path.lexists(app.parent/WORK):
            return night(None)
    status = feed.check(manual=manual)
    if status != 'ready':
        return result(status)
    update = feed.ready(manual=manual)
    if update is None:
        return result('disabled' if not manual and not feed.automatic() else 'refused')
    team = updater._team(current)

    def verify_copy(path):
        verify(path, team)

    @contextmanager
    def admission():
        # Hold the same lock as publication until commit or rollback. Re-read
        # the signed manifest and hash the exact archive after the last idle check.
        with feed.activation():
            require(feed.ready() == update, 'update_offer_changed')
            yield

    try:
        require(int(update.build) > int(build) and update.archive.parent == root, 'newer_build_required')
        with tempfile.TemporaryDirectory(dir=root, prefix='.unpack-') as directory:
            candidate = unpack(update, Path(directory))
            verify(candidate, team)
            offered = updater.runtime(candidate)
            require(updater._team(offered) == team and install_metadata(offered)['number'] == update.build,
                    'release_owner_mismatch')
            if manual:
                updater.inspect(candidate, install=True)
                return reply('ready', update.build)
            if not allowed(): return reply('disabled')
            return night(candidate, verify_copy, admission)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, zipfile.BadZipFile, zlib.error):
        return result('refused')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('night', 'check', 'settings', 'enable', 'disable'))
    args = parser.parse_args()
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    updater = FreshUpdater(home/'Library/Application Support/Polyform Studio Companion', home/'Library/LaunchAgents',
                           FreshServices(), legacy=legacy_paths(home))
    try:
        print(json.dumps(run_installed(updater, args.action)))
        return 0
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        print(json.dumps({'status': 'failed', 'printer_actions': 0}))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
