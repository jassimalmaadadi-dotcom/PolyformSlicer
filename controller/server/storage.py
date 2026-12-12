"""Shared, fail-closed allocation budget for private retained artifacts/stages.

The lock protocol is shared with StudioWorkerCore. There is no reservation
ledger to lose on restart: a writer scans actual bytes under the exclusive lock
and holds it until its write, fsync, admission and temporary cleanup finish.
"""
from contextlib import contextmanager
import os
from pathlib import Path
import re
import stat

if os.name != "nt":
    import fcntl

from .archive import MAX_ARTIFACT

DEFAULT_STORAGE_BUDGET = 4 << 30
DEFAULT_FREE_SPACE_RESERVE = 512 << 20
MAX_STORAGE_ENTRIES = 10_000
MAX_STORAGE_DEPTH = 32
MAX_STORAGE_INTEGER = (1 << 63) - 1
LOCK_NAME = ".storage-budget.lock"


class StorageError(Exception):
    def __init__(self, code, status=507):
        self.code, self.status = code, status
        super().__init__(code)


def validate_limits(storage_budget_bytes, free_space_reserve_bytes):
    if (type(storage_budget_bytes) is not int or not 1 <= storage_budget_bytes <= MAX_STORAGE_INTEGER or
            type(free_space_reserve_bytes) is not int or not 0 <= free_space_reserve_bytes <= MAX_STORAGE_INTEGER):
        raise StorageError("invalid_storage_configuration", 400)


class StorageBudget:
    def __init__(self, artifact_root, stage_root=None, *, storage_budget_bytes=DEFAULT_STORAGE_BUDGET,
                 free_space_reserve_bytes=DEFAULT_FREE_SPACE_RESERVE):
        validate_limits(storage_budget_bytes, free_space_reserve_bytes)
        self.artifact_root = Path(artifact_root)
        self.stage_root = Path(stage_root) if stage_root is not None else None
        self.roots = (self.artifact_root,) if self.stage_root is None else (self.artifact_root, self.stage_root)
        # The standalone core has no stage root or worker. Keep its lock with
        # the private ledger metadata, leaving its artifact directory contract
        # unchanged. Configured preparation always uses the shared stage lock.
        self.lock_root = self.stage_root or self.artifact_root.parent
        if self.stage_root is not None and (self.artifact_root == self.stage_root or
                self.artifact_root in self.stage_root.parents or self.stage_root in self.artifact_root.parents):
            raise StorageError("invalid_storage_configuration", 400)
        self.storage_budget_bytes = storage_budget_bytes
        self.free_space_reserve_bytes = free_space_reserve_bytes
        # Startup rescan verifies retained files, including partial copies. A
        # full store can be read/reconciled; allocations require free reserve.
        with self.reservation(0):
            pass

    @staticmethod
    def _private_directory(path):
        if not path.is_absolute() or path.resolve(strict=True) != path:
            raise StorageError("unsafe_storage_location")
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise StorageError("unsafe_storage_location")
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        opened = os.fstat(fd)
        if ((info.st_dev, info.st_ino) != (opened.st_dev, opened.st_ino) or not stat.S_ISDIR(opened.st_mode) or
                opened.st_uid != os.geteuid() or stat.S_IMODE(opened.st_mode) != 0o700):
            os.close(fd)
            raise StorageError("unsafe_storage_location")
        return fd

    def _scan(self, root_fds):
        used = entries = 0
        aliases = {}
        device = os.fstat(root_fds[0]).st_dev
        def walk(directory_fd, depth, root_index):
            nonlocal used, entries
            # Stream entries and descend immediately: both entries and open
            # descriptors stay bounded even with a very wide directory.
            with os.scandir(directory_fd) as children:
                for child in children:
                    entries += 1
                    if entries > MAX_STORAGE_ENTRIES:
                        raise StorageError("storage_entry_limit")
                    info = child.stat(follow_symlinks=False)
                    if info.st_uid != os.geteuid() or info.st_dev != device:
                        raise StorageError("unsafe_storage_location")
                    mode = stat.S_IMODE(info.st_mode)
                    if stat.S_ISDIR(info.st_mode):
                        if mode != 0o700 or depth >= MAX_STORAGE_DEPTH:
                            raise StorageError("unsafe_storage_location")
                        nested = os.open(child.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                                         dir_fd=directory_fd)
                        try:
                            opened = os.fstat(nested)
                            if ((info.st_dev, info.st_ino) != (opened.st_dev, opened.st_ino) or
                                    not stat.S_ISDIR(opened.st_mode) or opened.st_uid != os.geteuid() or
                                    stat.S_IMODE(opened.st_mode) != 0o700):
                                raise StorageError("unsafe_storage_location")
                            walk(nested, depth + 1, root_index)
                        finally:
                            os.close(nested)
                    elif stat.S_ISREG(info.st_mode):
                        if mode not in (0o400, 0o600) or info.st_size > MAX_ARTIFACT:
                            raise StorageError("unsafe_storage_location")
                        if info.st_nlink != 1:
                            # Preserve the core's old interrupted immutable-link
                            # recovery. Preparation uses the strict worker rule.
                            if self.stage_root is not None or root_index != 0 or depth != 0 or mode != 0o400:
                                raise StorageError("unsafe_storage_location")
                            aliases.setdefault((info.st_dev, info.st_ino), []).append((child.name, info.st_nlink))
                        used += info.st_size  # count each retained pathname conservatively
                    else:
                        raise StorageError("unsafe_storage_location")
        for root_index, root_fd in enumerate(root_fds):
            if os.fstat(root_fd).st_dev != device:
                raise StorageError("unsafe_storage_location")
            walk(root_fd, 0, root_index)
        for names in aliases.values():
            targets = [name for name, _ in names if re.fullmatch(r"[0-9a-f]{64}-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.3mf", name)]
            incoming = [name for name, _ in names if re.fullmatch(r"\.incoming-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", name)]
            if len(targets) != 1 or len(incoming) != len(names) - 1 or any(links != len(names) for _, links in names):
                raise StorageError("unsafe_storage_location")
        return used

    @staticmethod
    def _open_lock(directory_fd):
        flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
        # The shared worker protocol tolerates a bounded first-creation race.
        # Retry only opening/creating this inert lock, never an artifact write.
        for _ in range(3):
            try:
                return os.open(LOCK_NAME, flags, dir_fd=directory_fd)
            except FileNotFoundError:
                try:
                    return os.open(LOCK_NAME, flags | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory_fd)
                except (FileExistsError, FileNotFoundError):
                    continue
        raise StorageError("storage_unavailable")

    @contextmanager
    def reservation(self, additional_bytes):
        if type(additional_bytes) is not int or not 0 <= additional_bytes <= MAX_ARTIFACT:
            raise StorageError("invalid_storage_allocation", 400)
        root_fds = []
        lock_directory_fd = None
        lock_fd = None
        try:
            for root in self.roots:
                root_fds.append(self._private_directory(root))
            if any(os.fstat(root_fd).st_dev != os.fstat(root_fds[0]).st_dev for root_fd in root_fds):
                raise StorageError("unsafe_storage_location")
            lock_directory_fd = root_fds[-1] if self.stage_root is not None else self._private_directory(self.lock_root)
            lock_root = lock_directory_fd
            lock_fd = self._open_lock(lock_root)
            info = os.fstat(lock_fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or
                    stat.S_IMODE(info.st_mode) != 0o600):
                raise StorageError("unsafe_storage_location")
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise StorageError("storage_busy", 409) from None
            # Reject a substituted lock inode or root after taking the lock.
            named = os.stat(LOCK_NAME, dir_fd=lock_root, follow_symlinks=False)
            if ((named.st_dev, named.st_ino) != (info.st_dev, info.st_ino) or
                    not stat.S_ISREG(named.st_mode) or named.st_uid != os.geteuid() or named.st_nlink != 1 or
                    stat.S_IMODE(named.st_mode) != 0o600):
                raise StorageError("unsafe_storage_location")
            actual, held = self.lock_root.lstat(), os.fstat(lock_root)
            if ((actual.st_dev, actual.st_ino) != (held.st_dev, held.st_ino) or not stat.S_ISDIR(actual.st_mode) or
                    actual.st_uid != os.geteuid() or stat.S_IMODE(actual.st_mode) != 0o700):
                raise StorageError("unsafe_storage_location")
            for root, root_fd in zip(self.roots, root_fds):
                actual, held = root.lstat(), os.fstat(root_fd)
                if ((actual.st_dev, actual.st_ino) != (held.st_dev, held.st_ino) or not stat.S_ISDIR(actual.st_mode) or
                        actual.st_uid != os.geteuid() or stat.S_IMODE(actual.st_mode) != 0o700):
                    raise StorageError("unsafe_storage_location")
            used = self._scan(root_fds)
            # Known over-quota retained files still permit read-only recovery.
            # Zero allocation checks integrity but never authorizes a write.
            if additional_bytes and used + additional_bytes > self.storage_budget_bytes:
                raise StorageError("storage_limit")
            if additional_bytes:
                available = os.fstatvfs(root_fds[0])
                if available.f_bavail * available.f_frsize < self.free_space_reserve_bytes + additional_bytes:
                    raise StorageError("storage_free_space_reserve")
            yield
        except (OSError, RuntimeError):
            raise StorageError("storage_unavailable") from None
        finally:
            if lock_fd is not None:
                os.close(lock_fd)
            if lock_directory_fd is not None and self.stage_root is None:
                os.close(lock_directory_fd)
            for root_fd in root_fds:
                os.close(root_fd)
