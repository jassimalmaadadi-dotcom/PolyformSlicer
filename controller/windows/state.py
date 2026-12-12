"""Windows-native private state adapter for the existing controller API."""
import os
import threading

from controller.server.native_server import NativeControllerService
from controller.server.service import ControllerError

from .pairing import canonical
from .vault import file_info, secure_directory, write_private


class ModelRestrictions:
    """Retain restrictive model observations in the private Windows state root."""
    def __init__(self, root):
        self.path = root / "model-restrictions.json"
        self.lock = threading.RLock()
        self.failed = False
        self.serials = set()
        try:
            import json
            if os.path.lexists(self.path):
                if file_info(self.path).st_size > 65536:
                    raise OSError("unsafe_model_state")
                values = json.loads(self.path.read_bytes())
                if type(values) is not list or not all(self.valid(v) for v in values):
                    raise ValueError("invalid_model_state")
                self.serials = set(values)
        except (ValueError, OSError):
            self.failed = True

    @staticmethod
    def valid(serial):
        return type(serial) is str and len(serial) == 64 and all(c in "0123456789abcdef" for c in serial)

    def restricted(self, serial):
        with self.lock:
            return self.failed or not self.valid(serial) or serial in self.serials

    def remember(self, serial):
        with self.lock:
            if self.failed or not self.valid(serial):
                self.failed = True
                return False
            if serial not in self.serials:
                try:
                    write_private(self.path, canonical(sorted(self.serials | {serial})))
                    self.serials.add(serial)
                except OSError:
                    self.failed = True
                    return False
            return True

    def close(self):
        with self.lock:
            self.failed = True


class WindowsControllerService(NativeControllerService):
    """Controller using a per-user Windows state and artifact store."""
    @staticmethod
    def _state_resources(directory, stage_root, storage_budget_bytes, free_space_reserve_bytes):
        if stage_root is not None:
            raise ControllerError("windows_artifact_storage_unavailable", 501)
        from .artifacts import WindowsArtifactBudget
        root = secure_directory(directory, create=True, protected=True)
        artifacts = secure_directory(root / "artifacts", create=True, protected=True)
        storage = WindowsArtifactBudget(artifacts, storage_budget_bytes=storage_budget_bytes,
                                        free_space_reserve_bytes=free_space_reserve_bytes)
        return root, artifacts, ModelRestrictions(root), storage

    @staticmethod
    def _lock_database(root):
        import msvcrt
        path = root / ".controller.lock"
        try:
            if not path.exists():
                with path.open("xb") as stream:
                    stream.write(b"\0")
        except FileExistsError:
            pass
        file_info(path)
        descriptor = os.open(path, os.O_RDWR | os.O_BINARY)
        try:
            msvcrt.locking(descriptor, msvcrt.LK_NBLCK, 1)
        except OSError:
            os.close(descriptor)
            raise ControllerError("controller_already_running", 409) from None
        try:
            database = root / "jobs.sqlite3"
            if not database.exists():
                with database.open("xb"):
                    pass
            for name in (database.name, database.name + "-shm", database.name + "-wal", database.name + "-journal"):
                path = root / name
                if os.path.lexists(path):
                    file_info(path)
        except BaseException:
            os.close(descriptor)
            raise
        return database, descriptor

    def transfers(self):
        from .artifacts import WindowsArtifactTransfers
        with self.lock:
            if self.artifact_transfers is None:
                self.artifact_transfers = WindowsArtifactTransfers(self)
            return self.artifact_transfers

    def upload(self, artifact_id, expected_sha, count, source):
        from .artifacts import upload_artifact
        return upload_artifact(self, artifact_id, expected_sha, count, source)

    def status(self):
        result = super().status()
        result["native_companion"]["platform"] = "windows"
        return result
