"""Durable restrictive-only model observations, keyed by verified serial digest.

A marker grants nothing. The directory is private and markers are never
replaced or deleted here. Any filesystem uncertainty fails closed.
"""
import os
import re
import stat
import threading

class ModelRestrictions:
    def __init__(self, root):
        self.lock = threading.RLock()
        self.failed = False
        self.dirfd = None
        try:
            rootfd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
            try:
                rootinfo = os.fstat(rootfd)
                if rootinfo.st_uid != os.geteuid() or stat.S_IMODE(rootinfo.st_mode) != 0o700:
                    raise OSError('private_root_required')
                try: os.mkdir('model-restrictions', 0o700, dir_fd=rootfd)
                except FileExistsError: pass
                self.dirfd = os.open('model-restrictions', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=rootfd)
                info = os.fstat(self.dirfd)
                if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
                    raise OSError('private_directory_required')
                os.fsync(rootfd)
            finally: os.close(rootfd)
        except OSError:
            self.failed = True
            if self.dirfd is not None: os.close(self.dirfd); self.dirfd = None

    @staticmethod
    def _valid(serial):
        return type(serial) is str and re.fullmatch(r'[a-f0-9]{64}', serial) is not None

    def restricted(self, serial):
        with self.lock:
            if self.failed or not self._valid(serial): return True
            try:
                info = os.stat(serial, dir_fd=self.dirfd, follow_symlinks=False)
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size != 0 or info.st_nlink != 1:
                    self.failed = True
                return True
            except FileNotFoundError: return False
            except OSError: self.failed = True; return True

    def remember(self, serial):
        with self.lock:
            if self.failed or not self._valid(serial): self.failed = True; return False
            try:
                try:
                    fd = os.open(serial, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=self.dirfd)
                except FileExistsError:
                    if not self.restricted(serial): self.failed = True; return False
                    return not self.failed
                try: os.fchmod(fd, 0o600); os.fsync(fd)
                finally: os.close(fd)
                os.fsync(self.dirfd)
                return True
            except OSError: self.failed = True; return False

    def close(self):
        with self.lock:
            if self.dirfd is not None: os.close(self.dirfd); self.dirfd = None
            self.failed = True
