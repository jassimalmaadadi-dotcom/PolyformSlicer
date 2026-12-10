"""Pinned upstream inputs shared by the native build and resource tools."""
import hashlib
import os
from pathlib import Path
import subprocess

REPO = Path(__file__).resolve().parents[1]
BUILD = REPO / "build" / "native"
OPENSSL_VERSION = "3.5.9"
OPENSSL_ARCHIVE_SHA256 = "603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a"
UPSTREAM_URL = "https://github.com/bambulab/BambuStudio.git"
UPSTREAM_COMMIT = "56a57d00a591360cf41bf21383915ee5bf357be5"
P3C_PROFILES_COMMIT = "7aff212e8ab491fb29065973e65de5e5fe0918b8"
P3C_PROFILE_PATHS = (
    "/version.inc",
    "/LICENSE",
    "/resources/profiles/BBL.json",
    "/resources/profiles/BBL/machine/*.json",
    "/resources/profiles/BBL/process/*.json",
    "/resources/profiles/BBL/filament/*.json",
    "/resources/profiles/BBL/Bambu Lab P3C_cover.png",
    "/resources/printers/N11.json",
)

def upstream_source():
    return Path(os.environ.get("STUDIO_UPSTREAM_SOURCE", BUILD / "upstream")).resolve()

def p3c_profile_source(build=BUILD):
    return Path(os.environ.get("STUDIO_P3C_PROFILE_SOURCE", build / "p3c-profiles")).resolve()

def verify_p3c_profile_source(source):
    if not (source / "version.inc").is_file():
        raise SystemExit("Run scripts/native-build.py fetch-profiles or set STUDIO_P3C_PROFILE_SOURCE to the pinned P3C profile checkout.")
    verify_upstream(source, P3C_PROFILES_COMMIT)

def verify_upstream(source, revision=UPSTREAM_COMMIT):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(source), *args], text=True).strip()
    if not (source / "version.inc").is_file():
        raise SystemExit("Run scripts/native-build.py fetch or set STUDIO_UPSTREAM_SOURCE to the pinned upstream checkout.")
    if git("rev-parse", "--show-toplevel") != str(source) or git("rev-parse", "HEAD") != revision:
        raise SystemExit("Native resources require the pinned Bambu Studio revision.")
    if git("status", "--porcelain", "--untracked-files=no"):
        raise SystemExit("Native resources require unchanged, tracked upstream files.")

def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()
