"""Per-user Windows ACLs and DPAPI storage for Companion setup secrets."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import stat

if os.name == "nt":
    import ntsecuritycon
    import pywintypes
    import win32api
    import win32con
    import win32crypt
    import win32event
    import win32file
    import win32security

# The previous Windows release used this DPAPI description and storage directory.
# Both are stable installation identifiers independent of the displayed product name.
VAULT_DESCRIPTION = "PolyformSlicer Companion"
MOVEFILE_WRITE_THROUGH = 0x8  # WinBase.h, omitted by win32con in pywin32 312.


def user_sid():
    token = win32security.OpenProcessToken(win32api.GetCurrentProcess(), win32con.TOKEN_QUERY)
    try:
        return win32security.GetTokenInformation(token, win32security.TokenUser)[0]
    finally:
        token.Close()


def _ensure_user_file_owner(sid):
    # A child inherits its directory's ACL, but takes its owner from the
    # process token. Elevated tokens may otherwise give it a group owner.
    process = win32api.GetCurrentProcess()
    token = win32security.OpenProcessToken(process, win32con.TOKEN_QUERY)
    try:
        if win32security.GetTokenInformation(token, win32security.TokenOwner) == sid:
            return
    finally:
        token.Close()
    token = win32security.OpenProcessToken(process, win32con.TOKEN_QUERY | win32con.TOKEN_ADJUST_DEFAULT)
    try:
        win32security.SetTokenInformation(token, win32security.TokenOwner, sid)
        if win32security.GetTokenInformation(token, win32security.TokenOwner) != sid:
            raise OSError("unsafe_companion_acl")
    finally:
        token.Close()


def secure_directory(path, *, create=False, protected=False):
    """Require a real Windows directory whose DACL grants only this user and SYSTEM."""
    path = Path(path).absolute()
    if path.resolve() != path:
        raise OSError("unsafe_companion_directory")
    sid = user_sid()
    system = win32security.CreateWellKnownSid(win32security.WinLocalSystemSid, None)
    if create and not path.exists():
        account = win32security.ConvertSidToStringSid(sid)
        # D:P prevents inherited grants. OI and CI carry user/SYSTEM access
        # to files and directories created under the vault.
        sddl = f"O:{account}D:P(A;OICI;FA;;;{account})(A;OICI;FA;;;SY)"
        attributes = win32security.SECURITY_ATTRIBUTES()
        attributes.SECURITY_DESCRIPTOR = win32security.ConvertStringSecurityDescriptorToSecurityDescriptor(
            sddl, win32security.SDDL_REVISION_1
        )
        try:
            win32file.CreateDirectory(str(path), attributes)
        except (OSError, pywintypes.error) as error:
            if getattr(error, "winerror", None) != 183:
                raise OSError("unsafe_companion_directory") from None
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
        raise OSError("unsafe_companion_directory")
    check_acl(path, sid=sid, system=system, protected=protected)
    if create:
        # SQLite opens its WAL and shared-memory files itself. Establish the
        # owner before either it or our own writers can create children.
        _ensure_user_file_owner(sid)
    return path


def check_acl(path, *, sid=None, system=None, protected=False):
    sid = sid or user_sid()
    system = system or win32security.CreateWellKnownSid(win32security.WinLocalSystemSid, None)
    try:
        descriptor = win32security.GetNamedSecurityInfo(
            str(path), win32security.SE_FILE_OBJECT,
            win32security.OWNER_SECURITY_INFORMATION | win32security.DACL_SECURITY_INFORMATION
        )
    except pywintypes.error:
        raise OSError("unsafe_companion_acl") from None
    dacl = descriptor.GetSecurityDescriptorDacl()
    control, _ = descriptor.GetSecurityDescriptorControl()
    if descriptor.GetSecurityDescriptorOwner() != sid or dacl is None or (
        protected and not control & win32security.SE_DACL_PROTECTED
    ):
        raise OSError("unsafe_companion_acl")
    trustees = []
    for index in range(dacl.GetAceCount()):
        header, permission, trustee = dacl.GetAce(index)
        if header[0] != win32security.ACCESS_ALLOWED_ACE_TYPE or trustee not in (sid, system):
            raise OSError("unsafe_companion_acl")
        if permission & ntsecuritycon.FILE_ALL_ACCESS == ntsecuritycon.FILE_ALL_ACCESS:
            trustees.append(trustee)
    if sid not in trustees:
        raise OSError("unsafe_companion_acl")


def file_info(path, *, directory=False):
    info = Path(path).lstat()
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    if (
        not expected(info.st_mode) or info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT
        or (not directory and info.st_nlink != 1)
    ):
        raise OSError("unsafe_companion_file")
    check_acl(path)
    return info


def protect(payload):
    try:
        return win32crypt.CryptProtectData(payload, VAULT_DESCRIPTION, None, None, None, 1)
    except pywintypes.error:
        raise OSError("companion_state_write_failed") from None


def unprotect(payload):
    try:
        description, clear = win32crypt.CryptUnprotectData(payload, None, None, None, 1)
    except pywintypes.error:
        raise OSError("invalid_companion_secret") from None
    if description != VAULT_DESCRIPTION:
        raise OSError("invalid_companion_secret")
    return clear


def write_private(path, payload):
    path = Path(path)
    secure_directory(path.parent)
    if os.path.lexists(path):
        file_info(path)
    temporary = path.with_name(".state-" + secrets.token_hex(16))
    try:
        with temporary.open("xb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        file_info(temporary)
        win32file.MoveFileEx(str(temporary), str(path), win32con.MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)
    except pywintypes.error:
        raise OSError("companion_state_write_failed") from None
    finally:
        temporary.unlink(missing_ok=True)


class Vault:
    def __init__(self, path=None):
        base = Path(path) if path is not None else Path(os.environ["LOCALAPPDATA"]) / "PolyformSlicer Companion"
        self.root = secure_directory(base, create=True, protected=True)
        tls = self.root / "tls"
        if os.path.lexists(tls):
            secure_directory(tls, protected=True)
            for name in ("controller.pem", "controller-key.pem"):
                path = tls / name
                if os.path.lexists(path):
                    file_info(path)
                    path.unlink()

    def read(self, name):
        path = self.root / (name + ".dpapi")
        try:
            before = file_info(path)
        except FileNotFoundError:
            return None
        if before.st_size > 65536:
            raise OSError("invalid_companion_secret")
        with path.open("rb") as stream:
            opened = os.fstat(stream.fileno())
            if (before.st_dev, before.st_ino) != (opened.st_dev, opened.st_ino):
                raise OSError("unsafe_companion_file")
            return json.loads(unprotect(stream.read(65537)))

    def write(self, name, value):
        payload = json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode()
        write_private(self.root / (name + ".dpapi"), protect(payload))

    def remove(self, name):
        path = self.root / (name + ".dpapi")
        try:
            file_info(path)
            path.unlink()
        except FileNotFoundError:
            return

    @contextmanager
    def materialize_certificate(self, certificate, key):
        """ssl.SSLContext needs paths while loading; DPAPI remains source of truth."""
        key_dir = secure_directory(self.root / "tls", create=True, protected=True)
        cert_path, key_path = key_dir / "controller.pem", key_dir / "controller-key.pem"
        try:
            write_private(cert_path, certificate.encode("ascii"))
            write_private(key_path, key.encode("ascii"))
            yield cert_path, key_path
        finally:
            for path in (key_path, cert_path):
                try:
                    file_info(path)
                    path.unlink()
                except FileNotFoundError:
                    pass


@contextmanager
def instance(*, wait=0, update=False, runtime=False):
    sid = win32security.ConvertSidToStringSid(user_sid())
    prefix = "Global\\PolyformSlicerCompanionUpdate-" if update else "Local\\PolyformSlicerCompanion-"
    if runtime:
        prefix = "Global\\PolyformSlicerCompanionRuntime-"
    mutex = win32event.CreateMutex(None, True, prefix + sid)
    acquired = win32api.GetLastError() != 183
    if not acquired:
        result = win32event.WaitForSingleObject(mutex, wait)
        acquired = result in (0, 128)
    try:
        yield acquired
    finally:
        if acquired:
            win32event.ReleaseMutex(mutex)
        mutex.Close()

@contextmanager
def app_instance(*, wait=0):
    # Retain the session mutex shared with historical installers and also
    # serialize this account's running Companion across Windows sessions.
    with instance(wait=wait, runtime=True) as exclusive:
        if not exclusive:
            yield False
            return
        with instance(wait=wait) as local:
            yield local
