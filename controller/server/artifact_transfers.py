"""Resumable immutable artifact admission; never a printer operation.

Only <=1 MiB chunk bodies enter memory. A FULL/WAL ledger commits offsets after
fsync; incomplete tail writes are discarded on the next explicit chunk PUT.
The existing archive validator is the sole final admission path.
"""
import hashlib
import json
import os
import stat
import threading
import time
from .lan_print import open_private_database
from .service import ControllerError, identity, sha
from .archive import MAX_ARTIFACT
from .storage import StorageError

CHUNK_BYTES = 1 << 20
MAX_TRANSFERS = 4096
MAX_ACTIVE = 4
IDLE_SECONDS = 15 * 60


def require(value, code="transfer_invalid_request", status=400):
    if not value: raise ControllerError(code, status)


class ArtifactTransfers:
    _open_database = staticmethod(open_private_database)

    def __init__(self, service):
        self.service = service
        self.lock = threading.RLock()
        self.db = self._open_database(service.root / "artifact-transfers.sqlite3")
        self.db.execute("""CREATE TABLE IF NOT EXISTS artifact_transfers (
            id TEXT PRIMARY KEY, controller TEXT NOT NULL, sha TEXT NOT NULL, bytes INTEGER NOT NULL,
            offset INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL, device INTEGER, inode INTEGER,
            result TEXT, created REAL NOT NULL, touched REAL)""")
        columns={row[1] for row in self.db.execute("PRAGMA table_info(artifact_transfers)")}
        if "touched" not in columns:self.db.execute("ALTER TABLE artifact_transfers ADD COLUMN touched REAL")
        self.db.execute("UPDATE artifact_transfers SET touched=created WHERE touched IS NULL")

    def close(self):
        with self.lock: self.db.close()

    def _row(self, identifier):
        row = self.db.execute("SELECT * FROM artifact_transfers WHERE id=?", (identity(identifier),)).fetchone()
        require(row is not None, "transfer_not_found", 404)
        require(row["controller"] == self.service.controller_id, "transfer_controller_changed", 409)
        return row

    def _path(self, identifier):
        return self.service.artifacts / (".transfer-" + identity(identifier))

    def _public(self, row):
        return {"schema_version": 1, "controller_id": row["controller"], "artifact_id": row["id"],
                "sha256": row["sha"], "byte_count": row["bytes"], "committed_bytes": row["offset"],
                "chunk_bytes": CHUNK_BYTES, "state": row["state"],
                "artifact": json.loads(row["result"]) if row["result"] else None}

    @staticmethod
    def _file_info(fd):
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and
                info.st_uid == os.geteuid() and info.st_nlink == 1, "transfer_file_changed", 409)
        return info

    @staticmethod
    def _stored_file_identity(info):
        # Windows can return IDs wider than SQLite's signed 64-bit INTEGER.
        # Bind oversized IDs as bytes so INTEGER affinity cannot round them.
        # Ordinary IDs keep the same form as existing transfer rows.
        return tuple(value if -(1 << 63) <= value < (1 << 63) else str(value).encode("ascii")
                     for value in (info.st_dev, info.st_ino))

    @staticmethod
    def _open_part(path, *, write):
        return os.open(path, (os.O_RDWR if write else os.O_RDONLY) | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)

    def _new_part(self, path):
        try:
            return os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        except FileExistsError:
            return self._open_part(path, write=True)

    def _sync_directory(self):
        directory = os.open(self.service.artifacts, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try: os.fsync(directory)
        finally: os.close(directory)

    def _open(self, row, write=False):
        fd = self._open_part(self._path(row["id"]), write=write)
        try:
            info = self._file_info(fd)
            require(self._stored_file_identity(info) == (row["device"], row["inode"]) and
                    row["offset"] <= info.st_size <= row["bytes"], "transfer_file_changed", 409)
            return fd
        except BaseException:
            os.close(fd)
            raise

    def _unlink_owned(self, row):
        try:
            fd = self._open(row)
        except FileNotFoundError: return
        try:
            named = self._path(row["id"]).lstat()
            require(self._stored_file_identity(named) == (row["device"], row["inode"]), "transfer_file_changed", 409)
            os.unlink(self._path(row["id"]))
        finally: os.close(fd)

    def _expire(self):
        # Byte staging only: no admitted artifact or printer ledger is removed.
        # GETs do not renew a lease. Each committed chunk renews it; its HTTP
        # deadline is at most60s, well below this15-minute idle interval.
        rows=self.db.execute("SELECT * FROM artifact_transfers WHERE state IN ('creating','uploading') AND touched <= ?",
                             (self.service.wall()-IDLE_SECONDS,)).fetchall()
        for row in rows:
            self.db.execute("UPDATE artifact_transfers SET state='cancelled' WHERE id=?",(row["id"],))
            if row["state"] != "creating":self._unlink_owned(row)

    def get(self, identifier):
        with self.lock:
            self._expire()
            return self._public(self._row(identifier))

    def begin(self, identifier, manifest):
        identifier = identity(identifier)
        require(type(manifest) is dict and set(manifest) == {"sha256", "byte_count"})
        digest, size = sha(manifest["sha256"]), manifest["byte_count"]
        require(type(size) is int and 1 <= size <= MAX_ARTIFACT, "artifact_size_limit", 413)
        with self.lock:
            self._expire()
            row = self.db.execute("SELECT * FROM artifact_transfers WHERE id=?", (identifier,)).fetchone()
            if row:
                require(row["controller"] == self.service.controller_id and row["sha"] == digest and row["bytes"] == size,
                        "transfer_id_conflict", 409)
                if row["state"] != "creating": return self._public(row)
            else:
                require(self.db.execute("SELECT COUNT(*) FROM artifact_transfers").fetchone()[0] < MAX_TRANSFERS,
                        "transfer_history_full", 409)
                require(self.db.execute("SELECT COUNT(*) FROM artifact_transfers WHERE state IN ('creating','uploading')").fetchone()[0] < MAX_ACTIVE,
                        "transfer_busy", 409)
                # Preflight the entire declared allocation, without holding a
                # filesystem lock across network requests. Each append reserves
                # its actual new bytes again under the shared store budget.
                try:
                    with self.service.storage.reservation(size): pass
                except StorageError as error: raise ControllerError(error.code, error.status) from None
                self.db.execute("INSERT INTO artifact_transfers(id,controller,sha,bytes,state,created,touched) VALUES(?,?,?,?,'creating',?,?)",
                                (identifier, self.service.controller_id, digest, size, self.service.wall(), self.service.wall()))
            path = self._path(identifier)
            fd = self._new_part(path)
            try:
                info = self._file_info(fd)
                require(info.st_size == 0, "transfer_file_changed", 409)
                os.fsync(fd)
                self._sync_directory()
                device, inode = self._stored_file_identity(info)
                self.db.execute("UPDATE artifact_transfers SET state='uploading',device=?,inode=? WHERE id=?",
                                (device, inode, identifier))
            finally: os.close(fd)
            return self._public(self._row(identifier))

    def put(self, identifier, offset, digest, count, source):
        require(type(offset) is int and offset >= 0)
        digest = sha(digest)
        require(type(count) is int and 1 <= count <= CHUNK_BYTES, "transfer_chunk_limit", 413)
        # HTTP has already bounded Content-Length. Short bodies never advance.
        data = bytearray(); deadline = time.monotonic() + 60
        read = getattr(source, "read1", source.read)
        while len(data) < count:
            require(time.monotonic() < deadline, "transfer_chunk_deadline", 408)
            block = read(min(65536, count - len(data)))
            require(time.monotonic() < deadline, "transfer_chunk_deadline", 408)
            require(block and len(block) <= count - len(data), "transfer_incomplete_chunk")
            data.extend(block)
        require(hashlib.sha256(data).hexdigest() == digest, "transfer_chunk_digest_mismatch", 422)
        with self.lock:
            self._expire()
            row = self._row(identifier)
            require(row["state"] == "uploading", "transfer_not_uploading", 409)
            require(offset <= row["offset"] and offset + count <= row["bytes"], "transfer_offset_conflict", 409)
            fd = self._open(row, write=True)
            try:
                if offset < row["offset"]:
                    require(offset + count <= row["offset"], "transfer_offset_conflict", 409)
                    os.lseek(fd, offset, os.SEEK_SET)
                    with os.fdopen(os.dup(fd), "rb") as previous:
                        require(previous.read(count) == data, "transfer_chunk_conflict", 409)
                    return self._public(row)
                try:
                    with self.service.storage.reservation(count):
                        # Own inode only; bytes beyond committed offset were an
                        # interrupted append, never an admitted artifact.
                        os.ftruncate(fd, row["offset"])
                        os.lseek(fd, offset, os.SEEK_SET)
                        written = 0
                        while written < count:
                            n = os.write(fd, data[written:])
                            require(n > 0, "transfer_write_failed", 500); written += n
                        os.fsync(fd)
                        self.db.execute("UPDATE artifact_transfers SET offset=?,touched=? WHERE id=?", (offset + count, self.service.wall(), row["id"]))
                except StorageError as error: raise ControllerError(error.code, error.status) from None
            finally: os.close(fd)
            return self._public(self._row(identifier))

    def complete(self, identifier):
        with self.lock:
            self._expire()
            row = self._row(identifier)
            if row["state"] == "completed": return self._public(row)
            require(row["state"] == "uploading" and row["offset"] == row["bytes"], "transfer_incomplete", 409)
            fd = self._open(row)
            with os.fdopen(fd, "rb") as source:
                # Existing SHA, archive/XML/ZIP/size checks and immutable UUID
                # admission run unchanged. This never submits a printer job.
                artifact, _ = self.service.upload(row["id"], row["sha"], row["bytes"], source)
            self.db.execute("UPDATE artifact_transfers SET state='completed',result=? WHERE id=?",
                            (json.dumps(artifact, sort_keys=True, separators=(",", ":")), row["id"]))
            self._unlink_owned(row)
            return self._public(self._row(identifier))

    def cancel(self, identifier):
        with self.lock:
            row = self._row(identifier)
            if row["state"] == "completed": return self._public(row)
            # Commit tombstone before removing only our private unadmitted copy.
            self.db.execute("UPDATE artifact_transfers SET state='cancelled' WHERE id=?", (row["id"],))
            if row["state"] != "creating": self._unlink_owned(row)
            return self._public(self._row(identifier))
