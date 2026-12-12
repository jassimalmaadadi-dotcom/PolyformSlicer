"""Stage a protected persistent copy of a qualified controller, without activation.

No server imports, process signals, sockets, authority writes or history edits.
Only artifact-location index entries change; all other database rows and all
staging journals retain their exact content. Originals are always preserved.
"""
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import sqlite3
import stat
import subprocess

from . import lifecycle as life


def bundle_native_host(destination, *, worker_executable, worker_sha256, signing_identity, application, python_runtime, source_overrides=None, source_additions=None):
    """Finish a staged, inactive copy under one signed native host identity.

    Executable Python code and its fixed launch policy are signed resources.
    Private credentials/state remain outside the bundle. This never activates
    a LaunchAgent or changes any printer-command authority.
    """
    destination = life.private_directory(destination)
    manifest_path = destination / 'private/manifest.json'
    policy = life.Policy(manifest_path)
    policy.admission(__import__('time').time())
    manifest = dict(policy.data)
    if manifest['allow_start']: life.reject('inactive_installation_required')
    candidate = life.exact_path(str(worker_executable))
    if hash_file(candidate) != worker_sha256: life.reject('migration_helper_changed')
    worker_path = Path(manifest['worker_config'])
    worker = life.json_object(life.read_file(worker_path, private=True))
    executable = Path(worker['executable'])
    app = next((p for p in executable.parents if p.suffix == '.app'), None)
    if app is None or app.parent != destination: life.reject('native_host_bundle_required')
    resources = app / 'Contents/Resources'
    resources.mkdir(exist_ok=True)
    runtime = resources / 'controller-runtime'
    previous = destination / 'previous-staged-runtime'
    if runtime.exists():
        # Upgrade only this inactive copied bundle. The active installation,
        # credentials, stages and database are not changed.
        if previous.exists(): life.reject('fresh_host_bundle_required')
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True, capture_output=True, timeout=30)
        runtime.rename(previous)
        (resources / 'controller-host.json').rename(destination / 'previous-host-policy.json')
    runtime.mkdir()
    source = runtime / 'server-source'
    shutil.copytree(policy.source_root, source, copy_function=shutil.copy2)
    for relative, replacement in (source_overrides or {}).items():
        rel = Path(relative)
        if (rel.is_absolute() or '..' in rel.parts or rel.parts[:2] != ('controller', 'server') or
                rel.suffix != '.py' or not (source / rel).is_file()): life.reject('invalid_source_override')
        supplied, digest = replacement
        content = life.read_file(supplied)
        if life.digest(content) != digest: life.reject('migration_source_changed')
        (source / rel).write_bytes(content)
    _stage_source_additions(source, source_additions)
    shutil.copy2(destination / 'lifecycle.py', runtime / 'lifecycle.py')
    # Bundle the complete interpreter/runtime, not just its launcher. -I alone
    # would still execute mutable site hooks and external standard-library code.
    python_root = life.exact_path(str(python_runtime))
    if not (python_root / 'bin/python3.12').is_file(): life.reject('qualified_python_runtime_required')
    # These build/manual aliases in the supplied runtime point back to its
    # extraction directory and are not used to execute Python. Do not ship
    # external links or follow them into unrelated files.
    def runtime_ignores(folder, names):
        path = Path(folder)
        return {'pkgconfig'} & set(names) if path == python_root / 'lib' else ({'man'} & set(names) if path == python_root / 'share' else set())
    if (previous / 'python').is_dir():
        (previous / 'python').rename(runtime / 'python')
    else:
        shutil.copytree(python_root, runtime / 'python', symlinks=True, ignore=runtime_ignores)
    macho = {b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xfe\xed\xfa\xce', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'}
    for path in (runtime / 'python').rglob('*'):
        if path.is_symlink():
            if not path.resolve().is_relative_to(runtime / 'python'): life.reject('external_runtime_link')
            continue
        if path.is_file():
            with path.open('rb') as stream: magic = stream.read(4)
            if magic in macho:
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', signing_identity, str(path)], check=True, capture_output=True, timeout=30)
    original_interpreter = manifest['interpreter']
    manifest['interpreter'] = str(runtime / 'python/bin/python3.12')
    manifest['files'].pop(original_interpreter, None)
    manifest['files'][manifest['interpreter']] = {'sha256': hash_file(manifest['interpreter']), 'private': False}
    shutil.copy2(candidate, executable)
    bootstrap = {'schema_version': 1, 'interpreter': manifest['interpreter'],
                 'interpreter_sha256': hash_file(manifest['interpreter']), 'manifest_path': str(manifest_path)}
    write_private(resources / 'controller-host.json', life.canonical(bootstrap))
    # The native host is responsible for its descendant report reader. The
    # reader's own plist cannot provide the parent app's usage description.
    # This is the inactive copied bundle; seal the metadata in the new signature.
    _set_host_local_network_usage(app)
    # The caller selected an existing local signing identity; no account/API access.
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', signing_identity, str(app)], check=True, capture_output=True, timeout=30)
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True, capture_output=True, timeout=30)
    worker.update(executable_sha256=hash_file(executable), application=str(life.exact_path(str(application))))
    worker_path.write_bytes(life.canonical(worker)); worker_path.chmod(0o600)
    manifest['source_root'] = str(source)
    manifest['source_files'] = {str(p): {'sha256': hash_file(p), 'private': False}
                                for p in source.rglob('*.py')}
    for path in (executable, worker_path):
        manifest['files'][str(path)] = {'sha256': hash_file(path), 'private': path == worker_path}
    manifest_path.write_bytes(life.canonical(manifest)); manifest_path.chmod(0o600)
    life.Policy(manifest_path).admission(__import__('time').time())
    return {'app': str(app), 'executable': str(executable), 'manifest': str(manifest_path),
            'guardian': str(runtime / 'lifecycle.py'), 'activated': False, 'physical_operations': 0}


def _stage_source_additions(source, additions):
    """Explicit new server modules in an inactive copy; never enables a route.

    Existing modules still use source_overrides. Prevalidate every addition
    before writing, then bundle_native_host seals all resulting Python files.
    """
    source = life.exact_path(str(source))
    pending = []
    for relative, replacement in (additions or {}).items():
        if not isinstance(relative, str): life.reject('invalid_source_addition')
        rel = Path(relative)
        # Only top-level modules of the existing server package are supported.
        if (relative != str(rel) or rel.is_absolute() or '..' in rel.parts or
                len(rel.parts) != 3 or rel.parts[:2] != ('controller', 'server') or
                rel.suffix != '.py' or rel.name == '__init__.py'):
            life.reject('invalid_source_addition')
        target = source / rel
        if (not target.parent.is_dir() or target.parent.resolve() != target.parent or
                target.exists() or target.is_symlink()):
            life.reject('invalid_source_addition')
        if not isinstance(replacement, (tuple, list)) or len(replacement) != 2:
            life.reject('invalid_source_addition')
        supplied, expected = replacement
        content = life.read_file(supplied)
        if life.digest(content) != expected: life.reject('migration_source_changed')
        pending.append((target, content))
    for target, content in pending:
        with target.open('xb') as stream:
            stream.write(content)


def _set_host_local_network_usage(app):
    """Add required purpose text to our inactive host; never change its identity."""
    path = app / 'Contents/Info.plist'
    try:
        metadata = plistlib.loads(life.read_file(path, maximum=65536))
    except (plistlib.InvalidFileException, ValueError, TypeError):
        life.reject('invalid_native_host_metadata')
    if (not isinstance(metadata, dict) or
            metadata.get('CFBundleIdentifier') != 'com.polyform.studio-controller-worker' or
            metadata.get('CFBundleExecutable') != 'studio-ax-worker' or
            metadata.get('CFBundlePackageType') != 'APPL'):
        life.reject('invalid_native_host_metadata')
    metadata['NSLocalNetworkUsageDescription'] = (
        'Read status from the printer you explicitly paired with this Mac controller.')
    path.write_bytes(plistlib.dumps(metadata, sort_keys=True))


def hash_file(path):
    result = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(65536), b''):
            result.update(block)
    return result.hexdigest()


def rows_digest(database, table):
    # SQLite returns BLOBs as bytes. Preserve their exact storage type/content;
    # decoding JSON/text would erase byte differences in immutable bindings.
    # A tagged object cannot collide with a SQLite scalar cell. Tables without
    # BLOBs retain their existing digest, including the empty-table sentinel.
    rows = [[{'$sqlite_blob_hex': cell.hex()} if isinstance(cell, bytes) else cell for cell in row]
            for row in database.execute('SELECT * FROM "' + table.replace('"', '""') + '"')]
    return life.digest(life.canonical({'rows': sorted(rows, key=life.canonical)}))


def history_digests_preserved(current, original, *, allowed_new_empty_tables=()):
    """Compare migration receipts without omitting old or newly populated rows."""
    additions = set(current) - set(original)
    empty = life.digest(life.canonical({'rows': []}))
    return (set(original) <= set(current) and additions <= set(allowed_new_empty_tables) and
            all(current[name] == value for name, value in original.items()) and
            all(current[name] == empty for name in additions))


def copy_regular(source, target, *, maximum=2 * 1024**3):
    source = life.exact_path(str(source))
    before = source.stat()
    if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or
            before.st_nlink != 1 or stat.S_IMODE(before.st_mode) not in (0o400, 0o600) or before.st_size > maximum):
        life.reject('unsafe_migration_file')
    descriptor = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(descriptor, 'rb') as stream, Path(target).open('xb') as output:
        os.fchmod(output.fileno(), stat.S_IMODE(before.st_mode))
        opened = os.fstat(stream.fileno())
        identity = lambda item: (item.st_dev, item.st_ino, item.st_size, item.st_mtime_ns, item.st_ctime_ns)
        if identity(opened) != identity(before): life.reject('migration_source_changed')
        shutil.copyfileobj(stream, output, 65536)
        output.flush(); os.fsync(output.fileno())
        if identity(os.fstat(stream.fileno())) != identity(before): life.reject('migration_source_changed')
    if hash_file(source) != hash_file(target): life.reject('migration_copy_mismatch')


def copy_private_tree(source, destination):
    source = life.private_directory(source)
    destination.mkdir(mode=0o700)
    count = 0
    for item in sorted(source.iterdir()):
        if item.is_symlink(): life.reject('unsafe_migration_file')
        target = destination / item.name
        if item.is_dir():
            count += copy_private_tree(item, target)
        else:
            copy_regular(item, target); count += 1
    return count


def write_private(path, data):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
    with os.fdopen(descriptor, 'wb') as stream:
        stream.write(data); stream.flush(); os.fsync(stream.fileno())


def artifact_source(filename, expected_root):
    path = Path(filename)
    resolved = path.resolve(strict=True)
    # Older prototype rows used macOS's system /tmp alias. Accept exactly that
    # alias, never a symlink introduced at an artifact or arbitrary ancestor.
    system_alias = (path.parts[:2] == ('/', 'tmp') and Path('/tmp').resolve() == Path('/private/tmp')
                    and resolved == Path('/private') / path.relative_to('/'))
    if (not path.is_absolute() or resolved.parent != expected_root or
            (path != resolved and not system_alias)):
        life.reject('migration_artifact_binding_mismatch')
    return resolved


def _tree_signature(root, *, bundle=False):
    """Byte/path inventory, including empty directories; no link following."""
    root = life.exact_path(str(root))
    result = {}
    for item in sorted(root.rglob('*')):
        relative = str(item.relative_to(root))
        if item.is_symlink():
            if not bundle or item.readlink().is_absolute() or not item.resolve(strict=True).is_relative_to(root):
                life.reject('unsafe_migration_file')
            result[relative] = ('link', str(item.readlink()))
        elif item.is_dir():
            result[relative] = ('directory', stat.S_IMODE(item.stat().st_mode))
        elif item.is_file():
            info = item.stat()
            if info.st_uid != os.geteuid() or info.st_nlink != 1 or info.st_mode & 0o022:
                life.reject('unsafe_migration_file')
            result[relative] = ('file', stat.S_IMODE(info.st_mode), hash_file(item))
        else:
            life.reject('unsafe_migration_file')
    return result


def _closed_bridge_signature(root):
    # The whole root is private, but the vendor library may create 0644 logs
    # and the pinned binary/certificates may be 0755/0644. Preserve modes under
    # the 0700 root; refuse writable/foreign directories and every symlink.
    life.private_directory(root)
    for entry in Path(root).rglob('*'):
        if entry.is_dir() and not entry.is_symlink():
            info = entry.stat()
            if info.st_uid != os.geteuid() or info.st_mode & 0o022:
                life.reject('unsafe_migration_file')
    return _tree_signature(root)


def _stage_existing_bridge(old, worker, destination, private, new):
    """Copy the already-authorized bridge topology, never create/enable one.

    Supported topology: executable and certificate tree within private root;
    plugin outside it. Private login/log/serial bytes are opaque, never parsed.
    """
    bridge = dict(worker['bambu_bridge'])
    root = life.private_directory(bridge['root'])
    executable = life.exact_path(bridge['executable'])
    certificates = life.exact_path(bridge['cert_dir'])
    plugin = life.exact_path(bridge['plugin'])
    if (not executable.is_relative_to(root) or certificates == root or not certificates.is_relative_to(root) or
            not certificates.is_dir() or plugin.is_relative_to(root) or destination.is_relative_to(root)):
        life.reject('unsupported_bridge_migration_topology')
    original = _closed_bridge_signature(root)
    if not (certificates/'slicer_base64.cer').is_file(): life.reject('missing_bridge_certificate')
    if hash_file(executable) != bridge['executable_sha256']:
        life.reject('migration_helper_changed')
    plugin_bytes = life.read_file(plugin, maximum=256 * 1024 * 1024)
    if life.digest(plugin_bytes) != bridge['plugin_sha256']:
        life.reject('migration_helper_changed')
    copied_root = private/'bambu-bridge'
    # symlinks=True prevents following a newly introduced link during copy;
    # both source and destination inventories then reject any such change.
    shutil.copytree(root, copied_root, symlinks=True, copy_function=shutil.copy2)
    if _closed_bridge_signature(root) != original or _closed_bridge_signature(copied_root) != original:
        life.reject('migration_source_changed')
    plugin_root = destination/'bridge-plugin'; plugin_root.mkdir(mode=0o700)
    copied_plugin = plugin_root/plugin.name
    write_private(copied_plugin, plugin_bytes)
    copied_plugin.chmod(stat.S_IMODE(plugin.stat().st_mode))
    if hash_file(plugin) != bridge['plugin_sha256'] or hash_file(copied_plugin) != bridge['plugin_sha256']:
        life.reject('migration_source_changed')
    copied_executable = copied_root/executable.relative_to(root)
    copied_certificates = copied_root/certificates.relative_to(root)
    # Keep all existing seals under this root (including an existing cert seal)
    # bound to exactly the same bytes, without sealing mutable login/log files
    # that the old manifest deliberately left unsealed.
    handled = set()
    for filename, seal in old['files'].items():
        source = Path(filename)
        if source == plugin: target = copied_plugin
        elif source.is_relative_to(root): target = copied_root/source.relative_to(root)
        else: continue
        if hash_file(target) != seal['sha256']: life.reject('migration_copy_mismatch')
        new['files'][str(target)] = dict(seal); handled.add(filename)
    # Existing bridge config pins helper/plugin. cert_dir has no tree hash in
    # that schema: the exact copied public certificate inventory is sealed now.
    for target, expected in ((copied_executable, bridge['executable_sha256']), (copied_plugin, bridge['plugin_sha256'])):
        if hash_file(target) != expected: life.reject('migration_copy_mismatch')
        new['files'].setdefault(str(target), {'sha256': expected, 'private': False})
    for target in copied_certificates.rglob('*'):
        if target.is_file():
            new['files'].setdefault(str(target), {'sha256': hash_file(target), 'private': False})
    bridge.update(executable=str(copied_executable), plugin=str(copied_plugin), root=str(copied_root), cert_dir=str(copied_certificates))
    worker['bambu_bridge'] = bridge
    # Preserve bambu_bridge_print value/presence exactly; never default it true.
    return handled


PRINTER_LINK_ID = 'org.polyform.Studio.ControllerPrinterLink'
PRINTER_LINK_ANCHORS_SHA256 = '36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0'
PRINTER_LINK_EXECUTABLE = 'Contents/MacOS/studio-printer-link'
PRINTER_LINK_ANCHORS = ('Contents/Resources/CoreResources/cert/printer.cer',
    'Contents/Resources/PrinterFileTransfer_CameraTrustPolicy.bundle/Contents/Resources/printer.cer')


def inspect_printer_link_bundle(bundle):
    """Offline inventory only: no helper launch, signature change or credential read.

    The caller still verifies the final code signature separately. This exact
    tree digest includes resources and modes, not just the Mach-O executable.
    """
    bundle = life.exact_path(str(bundle))
    if not bundle.is_dir() or bundle.suffix != '.app': life.reject('invalid_printer_link_bundle')
    for folder in (bundle, *bundle.rglob('*')):
        if folder.is_dir() and not folder.is_symlink():
            info = folder.stat()
            if info.st_uid != os.geteuid() or info.st_mode & 0o022: life.reject('unsafe_migration_file')
    inventory = _tree_signature(bundle)  # refuse every symlink or hardlinked file
    try: metadata = plistlib.loads(life.read_file(bundle/'Contents/Info.plist', maximum=65536))
    except (plistlib.InvalidFileException, ValueError, TypeError): life.reject('invalid_printer_link_bundle')
    if (not isinstance(metadata, dict) or metadata.get('CFBundleIdentifier') != PRINTER_LINK_ID or
            metadata.get('CFBundleExecutable') != 'studio-printer-link' or metadata.get('CFBundlePackageType') != 'APPL'):
        life.reject('invalid_printer_link_bundle')
    executable = bundle/PRINTER_LINK_EXECUTABLE
    if not executable.is_file() or not executable.stat().st_mode & stat.S_IXUSR:
        life.reject('invalid_printer_link_bundle')
    for relative in PRINTER_LINK_ANCHORS:
        if not (bundle/relative).is_file() or hash_file(bundle/relative) != PRINTER_LINK_ANCHORS_SHA256:
            life.reject('printer_link_trust_unavailable')
    return {'bundle_sha256': life.digest(life.canonical(inventory)),
            'executable_sha256': hash_file(executable),
            'files': {relative: entry[2] for relative, entry in inventory.items() if entry[0] == 'file'}}


def stage_printer_link(destination, *, helper_bundle, bundle_sha256):
    """Attach a reviewed sender to an inactive copy, ALWAYS disabled.

    No process launch, signing, Keychain access, database open or authority
    grant. An explicit later reviewed activation is required to enable it.
    """
    destination = life.private_directory(destination)
    if not (destination/'STAGING').is_file(): life.reject('inactive_installation_required')
    manifest_path = destination/'private/manifest.json'
    policy = life.Policy(manifest_path); policy.admission(__import__('time').time())
    if policy.data['allow_start'] or policy.data['schema_version'] != 4:
        life.reject('inactive_schema4_required')
    worker_path = Path(policy.data['worker_config'])
    if not worker_path.is_relative_to(destination): life.reject('independent_installation_required')
    original_worker = life.read_file(worker_path, private=True)
    original_manifest = life.read_file(manifest_path, private=True, maximum=1024 * 1024)
    worker = life.json_object(original_worker)
    if 'lan_print' in worker: life.reject('printer_link_already_configured')
    for module in ('supervised_server.py', 'printer_link.py', 'lan_print.py'):
        filename = str(policy.source_root/'controller/server'/module)
        if filename not in policy.data['source_files']: life.reject('printer_link_source_not_staged')
    source = life.exact_path(str(helper_bundle))
    before = inspect_printer_link_bundle(source)
    if before['bundle_sha256'] != bundle_sha256: life.reject('migration_helper_changed')
    root = destination/'private/printer-link'
    if root.exists(): life.reject('fresh_printer_link_destination_required')
    root.mkdir(mode=0o700)
    copied = root/'StudioPrinterLink.app'
    shutil.copytree(source, copied, symlinks=True, copy_function=shutil.copy2)
    if inspect_printer_link_bundle(source) != before or inspect_printer_link_bundle(copied) != before:
        life.reject('migration_source_changed')
    executable = copied/PRINTER_LINK_EXECUTABLE
    worker['lan_print'] = {'enabled': False, 'executable': str(executable),
                           'executable_sha256': before['executable_sha256'], 'root': str(root)}
    manifest = dict(policy.data); manifest['files'] = dict(policy.data['files'])
    for relative, digest in before['files'].items():
        manifest['files'][str(copied/relative)] = {'sha256': digest, 'private': False}
    proposed_worker = life.canonical(worker)
    manifest['files'][str(worker_path)] = {'sha256': life.digest(proposed_worker), 'private': True}
    # Preserve exact prior metadata before changing the inactive copy. A crash
    # between replacements leaves a seal mismatch, never an admitted service.
    write_private(root/'previous-worker.json', original_worker)
    write_private(root/'previous-manifest.json', original_manifest)
    write_private(root/'worker.next', proposed_worker)
    write_private(root/'manifest.next', life.canonical(manifest))
    os.replace(root/'worker.next', worker_path)
    os.replace(root/'manifest.next', manifest_path)
    life.Policy(manifest_path).admission(__import__('time').time())
    return {'manifest': str(manifest_path), 'executable': str(executable),
            'bundle_sha256': before['bundle_sha256'], 'enabled': False, 'activated': False,
            'credentials_read': False, 'physical_operations': 0, 'signature_verified': False}


def _stage_schema4_resources(old, worker, destination, private, new):
    # LAN helpers still need their own independent migration; never silently
    # leave an old executable/root path or drop an existing seal.
    if 'lan_print' in worker:
        life.reject('unsupported_schema4_migration_topology')
    reports, motion = dict(worker['reports']), dict(worker['motion'])
    report = life.exact_path(reports['executable'])
    qualification = life.exact_path(motion['qualification_path'])
    handled = {old[k] for k in ('config', 'worker_config', 'cert', 'key', 'interpreter')}
    handled.update((worker['executable'], str(report), str(qualification)))
    if 'bambu_bridge' in worker:
        handled.update(_stage_existing_bridge(old, worker, destination, private, new))
    if set(old['files']) - handled:
        life.reject('unsupported_schema4_migration_seal')
    report_seal, qualification_seal = old['files'][str(report)], old['files'][str(qualification)]
    if report_seal['sha256'] != reports['executable_sha256'] or qualification_seal['sha256'] != motion['qualification_sha256']:
        life.reject('migration_helper_changed')
    report_root = destination / 'report-helper'; report_root.mkdir(mode=0o700)
    app = next((parent for parent in report.parents if parent.suffix == '.app'), None)
    if app:
        original = _tree_signature(app, bundle=True)
        copied = report_root / app.name
        shutil.copytree(app, copied, symlinks=True, copy_function=shutil.copy2)
        if _tree_signature(app, bundle=True) != original or _tree_signature(copied, bundle=True) != original:
            life.reject('migration_source_changed')
        target_report = copied / report.relative_to(app)
    else:
        target_report = report_root / 'report-reader'
        raw = life.read_file(report, maximum=256 * 1024 * 1024)
        if life.digest(raw) != report_seal['sha256']: life.reject('migration_helper_changed')
        write_private(target_report, raw)
        target_report.chmod(stat.S_IMODE(report.stat().st_mode))
    if hash_file(target_report) != report_seal['sha256']: life.reject('migration_copy_mismatch')
    target_qualification = private / 'motion-qualification.json'
    copy_regular(qualification, target_qualification, maximum=65536)
    if hash_file(target_qualification) != qualification_seal['sha256']: life.reject('migration_copy_mismatch')
    source_motion = life.private_directory(motion['state_root'])
    motion_before = _tree_signature(source_motion)
    target_motion = private / 'motion-state'
    copy_private_tree(source_motion, target_motion)
    if _tree_signature(source_motion) != motion_before or _tree_signature(target_motion) != motion_before:
        life.reject('migration_source_changed')
    reports['executable'] = str(target_report)
    motion.update(qualification_path=str(target_qualification), state_root=str(target_motion))
    worker.update(reports=reports, motion=motion)
    new['files'][str(target_report)] = dict(report_seal)
    new['files'][str(target_qualification)] = dict(qualification_seal)


def _copy_auxiliary_state(source, destination):
    """Preserve known auxiliary ledgers by SQLite backup; opaque private files
    and directories stay byte-exact. Never initialize/recover a server ledger.
    """
    ledgers = {'lan-prints.sqlite3': ('lan_print_jobs', ('uploading', 'sending', 'sent')),
               'bridge-prints.sqlite3': ('bridge_print_jobs', ('accepted', 'sending'))}
    for name in ('jobs.sqlite3', *ledgers):
        if not (source/name).is_file() and any((source/(name+suffix)).exists() for suffix in ('-wal', '-shm')):
            life.reject('orphaned_migration_ledger')
    skip = {'artifacts', '.controller.lock', 'jobs.sqlite3'}
    skip.update(name + suffix for name in ('jobs.sqlite3', *ledgers) for suffix in ('-wal', '-shm'))
    copied = []
    for path in sorted(source.iterdir()):
        if path.name in skip: continue
        if path.is_symlink(): life.reject('unsafe_migration_file')
        target = destination / path.name
        if path.name in ledgers:
            info = path.stat()
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600:
                life.reject('unsafe_migration_file')
            table, active = ledgers[path.name]
            src = sqlite3.connect(path.as_uri()+'?mode=ro', uri=True, timeout=2)
            dst = None
            try:
                src.execute('PRAGMA query_only=ON')
                marks = ','.join('?' for _ in active)
                if src.execute('SELECT 1 FROM '+table+' WHERE state IN ('+marks+') LIMIT 1', active).fetchone():
                    life.reject('pending_work')
                schema = src.execute("SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name").fetchall()
                tables = [row[0] for row in src.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]
                saved = {name: rows_digest(src, name) for name in tables}
                write_private(target, b'')
                dst = sqlite3.connect(target, isolation_level=None)
                src.backup(dst)
                if (dst.execute('PRAGMA integrity_check').fetchall() != [('ok',)] or
                        dst.execute("SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name").fetchall() != schema or
                        any(rows_digest(src, name) != digest or rows_digest(dst, name) != digest for name, digest in saved.items())):
                    life.reject('migration_history_changed')
            finally:
                src.close()
                if dst is not None: dst.close()
        elif path.is_dir():
            original = _tree_signature(path)
            copy_private_tree(path, target)
            if _tree_signature(path) != original or _tree_signature(target) != original: life.reject('migration_source_changed')
        elif path.suffix in ('.sqlite3', '.sqlite', '.db'):
            life.reject('unsupported_migration_ledger')
        else:
            copy_regular(path, target)
        copied.append(path.name)
    return copied


def stage_existing(manifest_path, destination, *, guardian, launcher):
    policy = life.Policy(manifest_path)
    policy.admission(__import__('time').time())
    if policy.data['schema_version'] != 4:
        return _stage_existing(manifest_path, destination, guardian=guardian, launcher=launcher)
    import fcntl
    lock = life.exact_path(str(policy.state / '.controller.lock'))
    descriptor = os.open(lock, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600:
            life.reject('unsafe_migration_file')
        try: fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError: life.reject('controller_must_be_stopped')
        return _stage_existing(manifest_path, destination, guardian=guardian, launcher=launcher)
    finally:
        os.close(descriptor)


def _stage_existing(manifest_path, destination, *, guardian, launcher):
    policy = life.Policy(manifest_path)
    config = policy.admission(__import__('time').time())
    old = policy.data
    destination = Path(destination)
    if not destination.is_absolute() or destination.exists() or destination.parent.resolve(strict=True) != destination.parent:
        life.reject('fresh_persistent_destination_required')
    life.private_directory(destination.parent)
    destination.mkdir(mode=0o700)
    # Failed staging stays private and is not an installed/runnable deployment.
    write_private(destination / 'STAGING', b'Not activated. Preserve originals.\n')
    source_root = destination / 'server-source'
    source_root.mkdir(mode=0o700)
    seals = {}
    for filename, seal in old['source_files'].items():
        relative = Path(filename).relative_to(policy.source_root)
        target = source_root / relative; target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        content = life.read_file(filename)
        if life.digest(content) != seal['sha256']: life.reject('migration_source_changed')
        write_private(target, content)
        seals[str(target)] = {'sha256': life.digest(content), 'private': False}
    for name, source in [('lifecycle.py', guardian), ('host_launcher.py', launcher)]:
        write_private(destination / name, life.read_file(source))

    private = destination / 'private'; private.mkdir(mode=0o700)
    new = dict(old); new.update(source_root=str(source_root), source_files=seals, files={}, allow_start=False)
    for key in ('config', 'worker_config', 'cert', 'key', 'grant'):
        target = private / (key + Path(old[key]).suffix)
        copy_regular(old[key], target, maximum=1024*1024)
        new[key] = str(target)
    worker = life.json_object(life.read_file(new['worker_config'], private=True))
    old_stage = Path(worker['stage_root'])
    new_stage = private / 'stages'
    stages = copy_private_tree(old_stage, new_stage)
    helper_source = Path(worker['executable'])
    app = next((parent for parent in helper_source.parents if parent.suffix == '.app'), None)
    if app:
        # Existing signed bundle, unchanged; no new signature/permission grant.
        if any(path.is_symlink() and (path.readlink().is_absolute() or not path.resolve().is_relative_to(app)) for path in app.rglob('*')):
            life.reject('unsupported_helper_bundle_link')
        helper_root = destination / app.name
        shutil.copytree(app, helper_root, symlinks=True, copy_function=shutil.copy2)
        helper = helper_root / helper_source.relative_to(app)
    else:
        helper = destination / 'worker-executable'
        copy_regular(helper_source, helper)
    if hash_file(helper) != worker['executable_sha256']: life.reject('migration_helper_changed')
    if old['schema_version'] == 4:
        _stage_schema4_resources(old, worker, destination, private, new)
    worker.update(executable=str(helper), stage_root=str(new_stage))
    if old['schema_version'] not in (3, 4):
        worker['supervised_print_authorization_file'] = new['grant']
    # This replacement is a staged private configuration; originals are intact.
    Path(new['worker_config']).write_bytes(life.canonical(worker)); Path(new['worker_config']).chmod(0o600)
    state = private / 'state'; state.mkdir(mode=0o700); new['state'] = str(state)
    artifacts = state / 'artifacts'
    artifact_files = copy_private_tree(Path(old['state'])/'artifacts', artifacts)
    src = sqlite3.connect((Path(old['state'])/'jobs.sqlite3').as_uri()+'?mode=ro', uri=True, timeout=2)
    dst = sqlite3.connect(state / 'jobs.sqlite3', isolation_level=None)
    (state/'jobs.sqlite3').chmod(0o600)
    try:
        src.execute('PRAGMA query_only=ON'); src.backup(dst)
        tables = [row[0] for row in dst.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]
        before = {table: rows_digest(dst, table) for table in tables}
        if 'jobs' not in before or 'artifacts' not in before: life.reject('migration_schema_unqualified')
        artifact_rows = dst.execute('SELECT id,sha,bytes,path FROM artifacts').fetchall()
        for artifact_id, digest, byte_count, filename in artifact_rows:
            source = artifact_source(filename, Path(old['state'])/'artifacts')
            if source.stat().st_size != byte_count or hash_file(source) != digest:
                life.reject('migration_artifact_binding_mismatch')
            target = artifacts / source.name
            if target.stat().st_size != byte_count or hash_file(target) != digest:
                life.reject('migration_copy_mismatch')
            dst.execute('UPDATE artifacts SET path=? WHERE id=?', (str(target), artifact_id))
        after = {table: rows_digest(dst, table) for table in tables}
        if any(before[table] != after[table] for table in tables if table != 'artifacts'):
            life.reject('migration_history_changed')
        if dst.execute('PRAGMA integrity_check').fetchall() != [('ok',)]: life.reject('migration_database_invalid')
        if src.execute("SELECT count(*) FROM jobs WHERE state IN ('accepted','awaiting_execution','running')").fetchone()[0]:
            life.reject('pending_work')
        if any(rows_digest(src, table) != before[table] for table in tables): life.reject('migration_source_changed')
        job_count = dst.execute('SELECT count(*) FROM jobs').fetchone()[0]
    finally:
        src.close(); dst.close()
    auxiliary = _copy_auxiliary_state(Path(old['state']), state) if old['schema_version'] == 4 else []
    for key in ('config','worker_config','cert','key'):
        new['files'][new[key]] = {'sha256':hash_file(new[key]), 'private':True}
    new['files'][str(helper)] = {'sha256':hash_file(helper), 'private':False}
    new['files'][new['interpreter']] = old['files'][new['interpreter']]
    manifest = private / 'manifest.json'
    write_private(manifest, life.canonical(new))
    staged_policy = life.Policy(manifest); staged_policy.admission(__import__('time').time())
    if staged_policy.configuration() != config: life.reject('migration_pairing_changed')
    # Retain STAGING until an independent activation receipt is accepted.
    return {'manifest':str(manifest), 'destination':str(destination), 'job_count':job_count,
            'jobs_sha256':before['jobs'], 'non_artifact_tables_unchanged':len(tables)-1,
            'artifacts_copied':len(artifact_rows), 'stage_files_copied':stages,
            'artifact_files_preserved':artifact_files, 'auxiliary_state_copied':auxiliary,
            'pairing_unchanged':True,'originals_preserved':True,'activated':False}
