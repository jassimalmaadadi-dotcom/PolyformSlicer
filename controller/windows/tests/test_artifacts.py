"""Exercise Windows artifact admission with the host platform's file primitives."""
import hashlib
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch
import uuid
import zipfile

from controller.server.service import ControllerService
from controller.windows import artifacts, jobs, vault
from controller.windows.state import WindowsControllerService


class WindowsFileOwnerTests(unittest.TestCase):
    def test_only_the_owner_default_changes_and_must_match_the_user(self):
        user = object()
        group = object()
        process = object()
        for before, after in ((user, user), (group, user), (group, group)):
            with self.subTest(owner_change_required=before is group, reset_succeeded=after is user):
                query, adjustable = Mock(), Mock()
                security = Mock(TokenOwner=4)
                security.OpenProcessToken.side_effect = (query, adjustable)
                security.GetTokenInformation.side_effect = (before, after)
                with (patch.object(vault, "win32security", security, create=True),
                      patch.object(vault, "win32api", Mock(GetCurrentProcess=Mock(return_value=process)), create=True),
                      patch.object(vault, "win32con", Mock(TOKEN_QUERY=8, TOKEN_ADJUST_DEFAULT=128), create=True)):
                    if after is user:
                        vault._ensure_user_file_owner(user)
                    else:
                        with self.assertRaisesRegex(OSError, "^unsafe_companion_acl$"):
                            vault._ensure_user_file_owner(user)
                query.Close.assert_called_once_with()
                if before is user:
                    security.OpenProcessToken.assert_called_once_with(process, 8)
                    security.SetTokenInformation.assert_not_called()
                    adjustable.Close.assert_not_called()
                else:
                    self.assertEqual(security.OpenProcessToken.call_args_list, [call(process, 8), call(process, 136)])
                    security.SetTokenInformation.assert_called_once_with(adjustable, security.TokenOwner, user)
                    adjustable.Close.assert_called_once_with()


    def test_native_acl_and_dpapi_errors_keep_safe_failure_types(self):
        class NativeError(Exception):
            pass

        crypto = Mock()
        crypto.CryptProtectData.side_effect = NativeError
        crypto.CryptUnprotectData.side_effect = NativeError
        security = Mock(SE_FILE_OBJECT=1, OWNER_SECURITY_INFORMATION=1, DACL_SECURITY_INFORMATION=4)
        security.GetNamedSecurityInfo.side_effect = NativeError
        with (patch.object(vault, "pywintypes", Mock(error=NativeError), create=True),
              patch.object(vault, "win32crypt", crypto, create=True),
              patch.object(vault, "win32security", security, create=True)):
            with self.assertRaisesRegex(OSError, "^unsafe_companion_acl$"):
                vault.check_acl(Path("fixture"), sid=object(), system=object())
            with self.assertRaisesRegex(OSError, "^companion_state_write_failed$"):
                vault.protect(b"fixture")
            with self.assertRaisesRegex(OSError, "^invalid_companion_secret$"):
                vault.unprotect(b"fixture")


class WindowsArtifactTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve(strict=True)
        if os.name == "nt":
            self.service = WindowsControllerService(root / "state", str(uuid.uuid4()), storage_budget_bytes=1 << 20,
                                                    free_space_reserve_bytes=0)
            self.addCleanup(self.service.close)
            self.transfers = self.service.transfers()
            return

        # The same artifact policy can run on POSIX with fixture file operations.
        root.chmod(0o700)
        self.service = ControllerService(root, str(uuid.uuid4()), free_space_reserve_bytes=0)
        self.addCleanup(self.service.close)

        def open_file(path, *, write=False, create=False, attributes=False):
            flags = (os.O_RDWR if write else os.O_RDONLY) | os.O_NOFOLLOW
            if create:
                flags |= os.O_EXCL | os.O_CREAT
            return os.open(path, flags, 0o600)

        def publish(temporary, target, expected_sha, count):
            self.assertFalse(target.exists())
            temporary.chmod(0o400)
            temporary.rename(target)

        for module, name, replacement in (
            (artifacts, "file_info", lambda path: Path(path).lstat()),
            (artifacts, "secure_directory", lambda path, **_: path),
            (artifacts, "open_private_file", open_file),
            (artifacts, "publish_immutable", publish),
            (jobs, "file_info", lambda path: Path(path).lstat()),
            (jobs, "secure_directory", lambda path, **_: path)
        ):
            self.enterContext(patch.object(module, name, replacement))
        self.service.storage = artifacts.WindowsArtifactBudget(self.service.artifacts, storage_budget_bytes=1 << 20,
                                                               free_space_reserve_bytes=0)
        self.service.upload = lambda *args: artifacts.upload_artifact(self.service, *args)
        self.transfers = artifacts.WindowsArtifactTransfers(self.service)
        self.addCleanup(self.transfers.close)

    @unittest.skipUnless(os.name == "nt", "requires native Windows file handles")
    def test_native_exclusive_open_refuses_to_replace_private_file(self):
        path = self.service.artifacts / "exclusive-open-check"
        descriptor = artifacts.open_private_file(path, create=True, write=True)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(b"original")
        with self.assertRaises(FileExistsError):
            artifacts.open_private_file(path, create=True, write=True)
        self.assertEqual(path.read_bytes(), b"original")

    def test_resume_admit_and_rehash_artifact_without_creating_printer_job(self):
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w") as archive:
            archive.writestr("[Content_Types].xml", b"<Types/>")
            archive.writestr("Metadata/plate_2.gcode", b"G1 X1 Y1\n")
        package = output.getvalue()
        digest = hashlib.sha256(package).hexdigest()
        identifier = str(uuid.uuid4())
        manifest = {"sha256": digest, "byte_count": len(package)}
        self.assertEqual(self.transfers.begin(identifier, manifest)["committed_bytes"], 0)
        for _ in range(2):
            committed = self.transfers.put(identifier, 0, digest, len(package), io.BytesIO(package))
            self.assertEqual(committed["committed_bytes"], len(package))
        completed = self.transfers.complete(identifier)
        self.assertEqual(completed["state"], "completed")
        self.assertEqual(self.transfers.complete(identifier), completed)
        item = self.service.lan_print_artifact(identifier)
        self.assertEqual(item["plates"], [2])
        with artifacts.verify_immutable(item["path"], digest, len(package)) as source:
            self.assertEqual(source.read(), package)
        self.assertEqual(self.service.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0], 0)
