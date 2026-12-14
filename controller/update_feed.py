"""Signed Companion update discovery. Never extracts, launches or installs an archive."""
import base64
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import ssl
import stat
import tempfile
import time
from urllib.parse import urlsplit

try:
    from .update_trust import COMPANION_UPDATE_PUBLIC_KEY
except ImportError:
    COMPANION_UPDATE_PUBLIC_KEY = ""  # An unprovisioned build cannot accept updates.

_BASE = "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/"
_FEED = _BASE + "companion-updates-v1/"
_ASSET_HOSTS = {"release-assets.githubusercontent.com", "objects.githubusercontent.com"}
_LIMIT = 16 * 1024
_MAX_ZIP = 512 * 1024 * 1024
_BLOCK = 256 * 1024
_BUILDS = {"macos-arm64": r"[1-9][0-9]{0,8}", "windows-x64": r"[1-9][0-9]{0,5}\.(?:0|[1-9][0-9]{0,5})"}
_FIELDS = {"schema", "channel", "platform", "build", "tag", "issued", "expires", "size", "sha256"}


@dataclass(frozen=True)
class Update:
    build: str
    archive: Path
    sha256: str


class _Disabled(Exception):
    pass


def _require(condition):
    if not condition:
        raise ValueError("invalid_companion_update")


def _version(platform, build):
    _require(platform in _BUILDS and type(build) is str and re.fullmatch(_BUILDS[platform], build))
    return tuple(map(int, build.split(".")))


def _asset(m):
    if m["platform"] == "macos-arm64":
        name = f"Polyform-Slicer-Companion-macOS-arm64-build{m['build']}.zip"
    else:
        name = "Polyform-Slicer-Companion-Windows-x64-Update.zip"
    return _BASE + m["tag"] + "/" + name


def _public_key():
    from cryptography.hazmat.primitives.asymmetric import ec
    point = base64.b64decode(COMPANION_UPDATE_PUBLIC_KEY, validate=True)
    _require(len(point) == 65 and point[0] == 4)
    return ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), point)


def _unique(pairs):
    result = dict(pairs)
    _require(len(result) == len(pairs))
    return result


def _verify(raw, key, platform, *, previous=False):
    """Verify the exact signed bytes before interpreting any download metadata."""
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec
    _require(0 < len(raw) <= _LIMIT)
    envelope = json.loads(raw.decode("ascii"), object_pairs_hook=_unique)
    _require(type(envelope) is dict and envelope.keys() == {"manifest", "signature"})
    body = base64.b64decode(envelope["manifest"], validate=True)
    signature = base64.b64decode(envelope["signature"], validate=True)
    key.verify(signature, body, ec.ECDSA(hashes.SHA256()))
    m = json.loads(body.decode("ascii"), object_pairs_hook=_unique)
    _require(type(m) is dict and m.keys() == _FIELDS)
    _require(m["schema"] == "polyform-slicer-companion-update-v1" and m["channel"] == "stable")
    _require(m["platform"] == platform)
    _version(platform, m["build"])
    _require(re.fullmatch(r"v[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}-companion\.[1-9][0-9]{0,11}", m["tag"]))
    if platform == "windows-x64":
        _require(m["tag"].endswith("." + m["build"].replace(".", "")))
    _require(re.fullmatch(r"[0-9a-f]{64}", m["sha256"]))
    _require(all(type(m[k]) is int for k in ("size", "issued", "expires")))
    _require(0 < m["size"] <= _MAX_ZIP and 0 < m["expires"] - m["issued"] <= 30 * 86400)
    # An expired signed record can still impose a rollback floor. Never install it.
    if not previous:
        now = time.time()
        _require(m["issued"] <= now + 300 and now < m["expires"])
    return m


def _chunks(url, limit):
    """Direct TLS, no system proxy, cookies, credentials, installation ID or referrer."""
    _require(url.startswith(_BASE))
    try:
        import certifi
    except ImportError:
        context = ssl.create_default_context()  # Windows system roots
    else:
        context = ssl.create_default_context(cafile=certifi.where())
    deadline = time.monotonic() + (30 if limit == _LIMIT else 300)
    for hop in range(3):
        _require(time.monotonic() < deadline and url.isascii() and len(url) <= 8192)
        _require(all(32 < ord(c) < 127 for c in url) and "\\" not in url)
        parts = urlsplit(url)
        _require(parts.scheme == "https" and not parts.fragment and parts.path.startswith("/"))
        _require(parts.netloc in _ASSET_HOSTS if hop else parts.netloc == "github.com")
        path = parts.path + ("?" + parts.query if parts.query else "")
        connection = http.client.HTTPSConnection(parts.netloc, timeout=15, context=context)
        try:
            connection.request("GET", path, headers={"User-Agent": "Polyform-Slicer-Companion", "Accept": "*/*"})
            with connection.getresponse() as response:
                if response.status in (301, 302, 303, 307, 308):
                    url = response.getheader("Location", "")
                    continue
                _require(response.status == 200 and response.getheader("Content-Encoding", "identity") == "identity")
                length = response.getheader("Content-Length")
                if length is not None:
                    _require(re.fullmatch("[0-9]{1,10}", length) and 0 < int(length) <= limit)
                total = 0
                while time.monotonic() < deadline:
                    chunk = response.read1(min(_BLOCK, limit + 1 - total))
                    if not chunk:
                        _require(total and (length is None or total == int(length)))
                        return
                    total += len(chunk)
                    _require(total <= limit)
                    yield chunk
                raise TimeoutError("update_transfer_timeout")
        finally:
            connection.close()
    raise ValueError("update_redirect_limit")


def _private(root):
    _require(root.is_absolute() and root.resolve() == root)
    if os.name == "nt":
        from .windows.vault import secure_directory
        secure_directory(root, create=True)
    else:
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = root.lstat()
        _require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700)


def _safe_file(path):
    if os.name == "nt":
        from .windows.vault import file_info
        return file_info(path)
    info = path.lstat()
    _require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
             and stat.S_IMODE(info.st_mode) == 0o600)
    return info


def _read(path, limit=_LIMIT):
    _require(_safe_file(path).st_size <= limit)
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    _require(0 < len(data) <= limit)
    return data


@contextmanager
def _publish(path):
    """Make a verified file visible in one rename. Failures leave no partial download."""
    temporary = tempfile.NamedTemporaryFile(mode="wb", dir=path.parent, delete=False)
    source = Path(temporary.name)
    try:
        with temporary:
            yield temporary
            temporary.flush()
            os.fsync(temporary.fileno())
        _safe_file(source)
        os.replace(source, path)
    finally:
        source.unlink(missing_ok=True)


@contextmanager
def _lock(root):
    # Cross-process and nonblocking. A second check cannot overwrite an in-flight one.
    path = root / "check.lock"
    fd = os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        _safe_file(path)
        if os.name == "nt":
            import msvcrt
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def _matches(path, manifest):
    try:
        if _safe_file(path).st_size != manifest["size"]:
            return False
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest() == manifest["sha256"]
    except FileNotFoundError:
        return False


class UpdateFeed:
    """Owns one platform's private download cache, separate from installation and printer state."""

    def __init__(self, root: Path, platform: str, current: str):
        self.root = Path(root)
        self.platform = platform
        self.current = current
        self._preference = self.root / "automatic"
        self._record = self.root / "latest.json"

    def _enabled(self):
        try:
            value = _read(self._preference, 4)
        except FileNotFoundError:
            return True
        _require(value in (b"on", b"off"))
        return value == b"on"

    def automatic(self) -> bool:
        try:
            _private(self.root)
            return self._enabled()
        except Exception:
            return False

    def set_automatic(self, enabled: bool) -> bool:
        try:
            _require(type(enabled) is bool)
            _private(self.root)
            with _publish(self._preference) as stream:
                stream.write(b"on" if enabled else b"off")
            return True
        except Exception:
            return False

    def _candidate(self, m):
        return Update(m["build"], self.root / (m["sha256"] + ".zip"), m["sha256"])

    def ready(self, *, manual=False):
        try:
            _private(self.root)
            if manual is not True and not self._enabled():
                return None
            raw = _read(self._record)
            key = _public_key()
            m = _verify(raw, key, self.platform)
            if _version(self.platform, m["build"]) <= _version(self.platform, self.current):
                return None
            candidate = self._candidate(m)
            if _matches(candidate.archive, m) and _read(self._record) == raw:
                _require(time.time() < m["expires"])
                if manual is True or self._enabled():
                    return candidate
        except Exception:
            pass  # Fail closed, including inaccessible private storage and a missing trust pin.
        return None

    @contextmanager
    def activation(self):
        """Keep final ready() validation and activation exclusive with offer publication."""
        _private(self.root)
        with _lock(self.root):
            yield

    def check(self, *, manual=False) -> str:
        try:
            _private(self.root)
            if manual is not True and not self._enabled():
                return "disabled"
            with _lock(self.root):
                return self._check(manual is True)
        except _Disabled:
            return "disabled"
        except Exception:
            # No unsigned fallback, partial files or signed redirect URLs in user-visible errors.
            return "unavailable"

    def _check(self, manual):
        current = _version(self.platform, self.current)
        key = _public_key()
        raw = b"".join(_chunks(_FEED + self.platform + ".json", _LIMIT))
        m = _verify(raw, key, self.platform)
        version = _version(self.platform, m["build"])
        _require(version >= current)
        try:
            old = _verify(_read(self._record), key, self.platform, previous=True)
        except FileNotFoundError:
            old = None
        if old:
            prior = _version(self.platform, old["build"])
            _require(version > prior or (version == prior and m["sha256"] == old["sha256"]
                                          and m["issued"] >= old["issued"]))
        if not manual and not self._enabled():
            return "disabled"
        # Remember the highest signed offer even after an interrupted download.
        with _publish(self._record) as record:
            record.write(raw)
        if old and (version == current or m["sha256"] != old["sha256"]):
            self._candidate(old).archive.unlink(missing_ok=True)
        if version == current:
            return "current"
        archive = self._candidate(m).archive
        if not _matches(archive, m):
            with _publish(archive) as output:
                digest = hashlib.sha256()
                size = 0
                next_check = 0
                for chunk in _chunks(_asset(m), m["size"]):
                    if not manual and time.monotonic() >= next_check:
                        if not self._enabled():
                            raise _Disabled
                        next_check = time.monotonic() + 1
                    size += len(chunk)
                    _require(size <= m["size"])
                    digest.update(chunk)
                    output.write(chunk)
                if not manual and not self._enabled():
                    raise _Disabled
                _require(size == m["size"] and digest.hexdigest() == m["sha256"])
                _require(time.time() < m["expires"])
        if not manual and not self._enabled():
            return "disabled"
        _require(time.time() < m["expires"])
        return "ready"
