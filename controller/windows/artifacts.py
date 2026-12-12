"""Private Windows artifact storage for the existing chunk and archive contracts."""
from contextlib import contextmanager
import hashlib
import json
import os
import shutil
import stat
import threading
import uuid

from controller.server.archive import ArchiveRejected, MAX_ARTIFACT, validate_archive
from controller.server.artifact_transfers import ArtifactTransfers, require
from controller.server.service import CHUNK, ControllerError, identity, sha
from controller.server.storage import MAX_STORAGE_ENTRIES, StorageError, validate_limits

from .vault import MOVEFILE_WRITE_THROUGH, file_info, secure_directory

FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000  # WinBase.h, omitted by win32con.


def open_private_file(path, *, write=False, create=False, attributes=False):
    """Return an exclusive-to-writes Windows descriptor for our own regular file."""
    import msvcrt
    import ntsecuritycon
    import pywintypes
    import win32con
    import win32file

    secure_directory(path.parent, protected=True)
    if not create:
        file_info(path)
    access = win32con.GENERIC_READ
    if write:
        access |= win32con.GENERIC_WRITE
    if attributes:
        access |= ntsecuritycon.FILE_WRITE_ATTRIBUTES
    try:
        handle = win32file.CreateFile(str(path), access, win32con.FILE_SHARE_READ, None,
                                      win32con.CREATE_NEW if create else win32con.OPEN_EXISTING,
                                      FILE_FLAG_OPEN_REPARSE_POINT, None)
    except (OSError, pywintypes.error) as error:
        if getattr(error, "winerror", None) in (80, 183) and create:
            raise FileExistsError() from None
        if getattr(error, "winerror", None) in (2, 3):
            raise FileNotFoundError() from None
        raise
    try:
        expected = file_info(path)
        descriptor = msvcrt.open_osfhandle(int(handle), (os.O_RDWR if write else os.O_RDONLY) | os.O_BINARY)
    except BaseException:
        handle.Close()
        raise
    handle.Detach()
    try:
        actual = os.fstat(descriptor)
        if (actual.st_dev, actual.st_ino) != (expected.st_dev, expected.st_ino):
            raise OSError("unsafe_companion_file")
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


class WindowsArtifactBudget:
    """One held reservation per operation, releasable on a different callback thread."""

    def __init__(self, root, *, storage_budget_bytes, free_space_reserve_bytes):
        validate_limits(storage_budget_bytes, free_space_reserve_bytes)
        self.root = root
        self.limit = storage_budget_bytes
        self.reserve = free_space_reserve_bytes
        self.held = 0
        self.lock = threading.Lock()
        self.used()

    def used(self):
        try:
            secure_directory(self.root, protected=True)
            used = 0
            with os.scandir(self.root) as entries:
                for index, entry in enumerate(entries, 1):
                    if index > MAX_STORAGE_ENTRIES:
                        raise StorageError("storage_entry_limit")
                    size = file_info(entry.path).st_size
                    if not 0 <= size <= 1 << 30:
                        raise StorageError("unsafe_storage_location")
                    used += size
            return used
        except OSError:
            raise StorageError("unsafe_storage_location") from None

    @contextmanager
    def reservation(self, size):
        if type(size) is not int or not 0 <= size <= 1 << 30:
            raise StorageError("invalid_storage_reservation", 400)
        with self.lock:
            if size and self.used() + self.held + size > self.limit:
                raise StorageError("storage_budget_exceeded")
            if size and shutil.disk_usage(self.root).free < self.reserve + self.held + size:
                raise StorageError("storage_free_space_reserve")
            self.held += size
        try:
            yield
        finally:
            with self.lock:
                self.held -= size


class WindowsArtifactTransfers(ArtifactTransfers):
    def _open_database(self, path):
        from .jobs import open_private_ledger
        return open_private_ledger(path)

    @staticmethod
    def _file_info(fd):
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_mode & stat.S_IWRITE and
                info.st_nlink == 1, "transfer_file_changed", 409)
        return info

    @staticmethod
    def _open_part(path, *, write):
        return open_private_file(path, write=write)

    def _new_part(self, path):
        try:
            return open_private_file(path, write=True, create=True)
        except FileExistsError:
            return self._open_part(path, write=True)

    def _sync_directory(self):
        # The partial fd already received FlushFileBuffers through os.fsync.
        # If the entry is lost on a crash the recorded inode will refuse a
        # resume; final publication uses write-through MoveFileEx below.
        pass

    def _unlink_owned(self, row):
        path = self._path(row["id"])
        try:
            descriptor = self._open(row)
        except FileNotFoundError:
            return
        os.close(descriptor)
        named = file_info(path)
        require(self._stored_file_identity(named) == (row["device"], row["inode"]), "transfer_file_changed", 409)
        path.unlink()


def verify_immutable(path, expected_sha, count):
    """Return an open, rehashed file whose Win32 handle excludes writes and replacement."""
    descriptor = open_private_file(path)
    source = os.fdopen(descriptor, "rb")
    try:
        first = os.fstat(descriptor)
        require(not first.st_mode & stat.S_IWRITE and first.st_size == count, "artifact_changed", 409)
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(CHUNK), b""):
            digest.update(block)
        final = os.fstat(descriptor)
        require(first.st_mtime_ns == final.st_mtime_ns and first.st_size == final.st_size and
                digest.hexdigest() == expected_sha, "artifact_changed", 409)
        source.seek(0)
        return source
    except BaseException:
        source.close()
        raise


def publish_immutable(temporary, target, expected_sha, count):
    import pywintypes
    import win32file

    os.chmod(temporary, stat.S_IREAD)
    try:
        win32file.MoveFileEx(str(temporary), str(target), MOVEFILE_WRITE_THROUGH)
    except (OSError, pywintypes.error) as error:
        if getattr(error, "winerror", None) not in (80, 183):
            raise
        # A crash after the move can leave the exact file before ledger commit.
        with verify_immutable(target, expected_sha, count):
            pass


def upload_artifact(service, artifact_id, expected_sha, count, source):
    artifact_id, expected_sha = identity(artifact_id), sha(expected_sha)
    if type(count) is not int or not 1 <= count <= MAX_ARTIFACT:
        raise ControllerError("artifact_size_limit", 413)
    if not service.upload_lock.acquire(blocking=False):
        raise ControllerError("upload_busy", 409)
    temporary = service.artifacts / (".incoming-" + str(uuid.uuid4()))
    owns_temporary = False
    try:
        with service.storage.reservation(count):
            with service.lock:
                prior = service.db.execute("SELECT * FROM artifacts WHERE id=?", (artifact_id,)).fetchone()
                if prior and (prior["sha"] != expected_sha or prior["bytes"] != count):
                    raise ControllerError("artifact_id_conflict", 409)
            descriptor = open_private_file(temporary, write=True, create=True)
            owns_temporary = True
            digest = hashlib.sha256()
            deadline = service.clock() + 300
            remaining = count
            with os.fdopen(descriptor, "wb") as output:
                while remaining:
                    if service.clock() >= deadline:
                        raise ControllerError("upload_deadline", 408)
                    block = source.read(min(CHUNK, remaining))
                    require(block and len(block) <= remaining, "incomplete_upload")
                    output.write(block)
                    digest.update(block)
                    remaining -= len(block)
                output.flush()
                os.fsync(output.fileno())
            require(digest.hexdigest() == expected_sha, "artifact_digest_mismatch", 422)
            try:
                plates = validate_archive(temporary, clock=service.clock)
            except ArchiveRejected:
                raise ControllerError("invalid_print_archive", 422) from None
            target = service.artifacts / (expected_sha + "-" + artifact_id + ".3mf")
            if prior:
                with verify_immutable(target, expected_sha, count):
                    pass
            else:
                publish_immutable(temporary, target, expected_sha, count)
                with verify_immutable(target, expected_sha, count):
                    pass
                with service.transaction():
                    service.db.execute("INSERT INTO artifacts VALUES(?,?,?,?,?)",
                                       (artifact_id, expected_sha, count, str(target), json.dumps(plates)))
        return {"artifact_id": artifact_id, "sha256": expected_sha, "byte_count": count}, prior is None
    except StorageError as error:
        raise ControllerError(error.code, error.status) from None
    finally:
        try:
            if owns_temporary and os.path.lexists(temporary):
                file_info(temporary)
                os.chmod(temporary, stat.S_IWRITE | stat.S_IREAD)
                temporary.unlink()
        finally:
            service.upload_lock.release()
