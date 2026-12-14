"""Offline Companion discovery through the production HTTPS, cache and verification paths."""
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import ssl
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

from controller import update_feed as feed

BASE = "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/"
NOW = 1800000000
TAG = "v1.1.4-companion.12476"


def b64(data):
    return base64.b64encode(data).decode("ascii")


def sign(key, body):
    return json.dumps({"manifest": b64(body), "signature": b64(key.sign(body, ec.ECDSA(hashes.SHA256())))}).encode()


class Response(io.BytesIO):
    def __init__(self, body=b"", status=200, **headers):
        super().__init__(body)
        self.status = status
        self.headers = headers

    def getheader(self, key, default=None):
        return self.headers.get(key, default)


class UpdateFeedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve() / "updates"
        self.key = ec.generate_private_key(ec.SECP256R1())
        public = self.key.public_key().public_bytes(serialization.Encoding.X962,
                                                   serialization.PublicFormat.UncompressedPoint)
        self.patch(feed, "COMPANION_UPDATE_PUBLIC_KEY", b64(public))
        self.clock = self.patch(feed.time, "time", return_value=NOW)
        # Intercept the socket boundary. No real network, keychain or installed app is involved.
        self.connect = self.patch(feed.http.client, "HTTPSConnection")
        self.route = self.connect.return_value
        self.responses = []
        self.route.getresponse.side_effect = lambda: self.responses.pop(0)
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("synthetic-companion-test.txt", b"synthetic" * 64000)
        self.zip = buf.getvalue()
        self.digest = hashlib.sha256(self.zip).hexdigest()
        self.client = feed.UpdateFeed(self.root, "macos-arm64", "30")

    def patch(self, obj, name, *args, **kwargs):
        change = patch.object(obj, name, *args, **kwargs)
        result = change.start()
        self.addCleanup(change.stop)
        return result

    def manifest(self, **changes):
        fields = dict(schema="polyform-slicer-companion-update-v1", channel="stable", platform="macos-arm64",
                      build="31", tag=TAG, sha256=self.digest, size=len(self.zip), issued=NOW, expires=NOW + 86400)
        fields.update(changes)
        return sign(self.key, json.dumps(fields, sort_keys=True, separators=(",", ":")).encode())

    def send(self, *items):
        self.responses.extend(i if isinstance(i, Response) else Response(i) for i in items)

    def urls(self):
        return ["https://" + host.args[0] + request.args[1]
                for host, request in zip(self.connect.call_args_list, self.route.request.call_args_list)]

    def test_real_zip_and_repeat_mac_updates(self):
        self.assertTrue(self.client.automatic())
        self.assertIsNone(self.client.ready())
        self.send(self.manifest(), self.zip)
        self.assertEqual(self.client.check(), "ready")
        self.assertEqual(self.urls(), [BASE + "companion-updates-v1/macos-arm64.json",
                                      BASE + TAG + "/Polyform-Slicer-Companion-macOS-arm64-build31.zip"])
        ready = self.client.ready()
        self.assertEqual((ready.build, ready.sha256), ("31", self.digest))
        self.assertEqual(ready.archive.read_bytes(), self.zip)
        with zipfile.ZipFile(ready.archive) as archive:
            self.assertIsNone(archive.testzip())
        self.send(self.manifest())
        self.assertEqual(self.client.check(), "ready")
        self.assertEqual(len(self.urls()), 3)  # Fresh metadata, no redundant package download.
        installed = feed.UpdateFeed(self.root, "macos-arm64", "31")
        self.assertIsNone(installed.ready())
        self.send(self.manifest())
        self.assertEqual(installed.check(), "current")
        self.assertFalse(ready.archive.exists())
        self.send(self.manifest(build="32"), self.zip)
        self.assertEqual(installed.check(), "ready")
        self.assertEqual(installed.ready().build, "32")
        if os.name != "nt":
            self.assertEqual(self.root.stat().st_mode & 0o777, 0o700)
            self.assertEqual(installed.ready().archive.stat().st_mode & 0o777, 0o600)

    def test_windows_update_only_numeric_versions_and_no_certifi(self):
        client = feed.UpdateFeed(self.root, "windows-x64", "124.75")
        self.send(self.manifest(platform="windows-x64", build="124.76"), self.zip)
        with patch.dict("sys.modules", {"certifi": None}):
            self.assertEqual(client.check(), "ready")
        self.assertEqual(self.urls(), [BASE + "companion-updates-v1/windows-x64.json",
                                      BASE + TAG + "/Polyform-Slicer-Companion-Windows-x64-Update.zip"])
        self.assertEqual(client.ready().build, "124.76")
        self.send(self.manifest(platform="windows-x64", build="124.100", tag="v1.1.5-companion.124100"))
        self.assertEqual(feed.UpdateFeed(self.root, "windows-x64", "124.99").check(), "ready")
        self.assertEqual(client.ready().build, "124.100")
        self.assertIsNone(self.client.ready())  # A Mac never accepts the Windows cache.

    def test_default_on_manual_only_relaunch_and_opt_back_in(self):
        self.assertTrue(self.client.set_automatic(False))
        relaunched = feed.UpdateFeed(self.root, "macos-arm64", "30")
        self.assertFalse(relaunched.automatic())
        self.assertEqual(relaunched.check(), "disabled")
        self.assertEqual(relaunched.check(manual="yes"), "disabled")
        self.connect.assert_not_called()
        self.send(self.manifest(), self.zip)
        self.assertEqual(relaunched.check(manual=True), "ready")
        self.assertFalse(relaunched.automatic())
        self.assertIsNone(relaunched.ready())
        self.assertEqual(relaunched.ready(manual=True).sha256, self.digest)
        self.assertTrue(relaunched.set_automatic(True))
        self.assertEqual(self.client.ready().build, "31")

    def test_disable_during_check_does_not_offer_or_fetch_package(self):
        def disable():
            self.assertTrue(self.client.set_automatic(False))
            return Response(self.manifest())
        self.route.getresponse.side_effect = disable
        self.assertEqual(self.client.check(), "disabled")
        self.assertIsNone(self.client.ready())
        self.assertEqual(self.connect.call_count, 1)

    def test_disable_during_package_download_discards_partial_bytes(self):
        def responses():
            yield Response(self.manifest())
            self.assertTrue(self.client.set_automatic(False))
            yield Response(self.zip)
        self.route.getresponse.side_effect = responses()
        self.assertEqual(self.client.check(), "disabled")
        self.assertIsNone(self.client.ready(manual=True))
        self.assertEqual({p.name for p in self.root.iterdir()}, {"automatic", "latest.json", "check.lock"})

    def test_socket_timeout_midstream_is_recoverable(self):
        class Timeout(Response):
            def read1(self, size):
                if self.tell():
                    raise TimeoutError()
                return super().read1(size)
        self.send(self.manifest(), Timeout(self.zip), self.manifest(), self.zip)
        self.assertEqual(self.client.check(), "unavailable")
        self.assertIsNone(self.client.ready())
        self.assertEqual(self.client.check(), "ready")
        self.assertEqual(self.client.ready().sha256, self.digest)

    def test_unavailable_is_distinct_from_current_or_rollback(self):
        self.send(Response(status=404), self.manifest(build="29"), self.manifest(build="30"))
        self.assertEqual(self.client.check(), "unavailable")
        self.assertEqual(self.client.check(), "unavailable")
        self.assertEqual(self.client.check(), "current")
        self.assertIsNone(self.client.ready())
        self.assertEqual(self.connect.call_count, 3)

    def test_fail_closed_before_network(self):
        for platform, current in [("macos-arm64", "031"), ("windows-x64", "124.x"),
                                  ("linux/../../etc", "31"), ("macos-arm64", None)]:
            self.assertEqual(feed.UpdateFeed(self.root, platform, current).check(), "unavailable")
        for pin in ("", "bad key", b64(bytes(65)), b64(b"\x04" * 65)):
            with patch.object(feed, "COMPANION_UPDATE_PUBLIC_KEY", pin):
                self.assertEqual(self.client.check(), "unavailable")
        self.connect.assert_not_called()

    def test_reject_even_signed_wrong_target_schema_size_channel_and_time(self):
        for invalid in [dict(platform="windows-x64"), dict(build="31.0"), dict(build="031"), dict(build=True),
                        dict(channel="beta"), dict(schema="another-product-v1"), dict(size=feed._MAX_ZIP + 1),
                        dict(size=True), dict(size=0), dict(issued=NOW + 301), dict(expires=NOW),
                        dict(expires=NOW + 31 * 86400), dict(issued="now"), dict(sha256="f" * 63),
                        dict(url="https://invalid.example"), dict(tag="../escape"), dict(tag="v1.1.4-beta.12476")]:
            with self.subTest(invalid=invalid):
                before = self.connect.call_count
                self.send(self.manifest(**invalid))
                self.assertEqual(self.client.check(), "unavailable")
                self.assertEqual(self.connect.call_count, before + 1)
                self.assertIsNone(self.client.ready())
        self.send(self.manifest(platform="windows-x64", build="124.77"))
        self.assertEqual(feed.UpdateFeed(self.root, "windows-x64", "124.75").check(), "unavailable")

    def test_reject_forged_manifest_and_duplicate_keys(self):
        original = json.loads(self.manifest())
        message = base64.b64decode(original["manifest"])
        tamper = message.replace(b'"build":"31"', b'"build":"32"')
        duplicate = message[:-1] + b',"build":"32"}'
        other = ec.generate_private_key(ec.SECP256R1())
        for raw in (sign(other, message), sign(self.key, duplicate),
                    json.dumps({**original, "manifest": b64(tamper)}).encode(),
                    self.manifest()[:-1] + b',"manifest":""}', b"not json", b"x" * (feed._LIMIT + 1)):
            self.send(raw)
            self.assertEqual(self.client.check(), "unavailable")
        self.assertFalse((self.root / "latest.json").exists())

    def test_recheck_signature_hash_expiry_and_platform_from_cache(self):
        self.send(self.manifest(), self.zip)
        self.assertEqual(self.client.check(), "ready")
        archive = self.client.ready().archive
        for replacement in (b"{}", self.manifest(platform="windows-x64", build="124.76"),
                            self.manifest(build="30"), self.manifest(expires=NOW)):
            (self.root / "latest.json").write_bytes(replacement)
            self.assertIsNone(self.client.ready(manual=True))
        (self.root / "latest.json").write_bytes(self.manifest())
        with patch.object(feed, "COMPANION_UPDATE_PUBLIC_KEY", ""):
            self.assertIsNone(self.client.ready())
        self.clock.return_value = NOW + 86400
        self.assertIsNone(self.client.ready())
        self.clock.return_value = NOW
        archive.write_bytes(self.zip[:-1] + b"!")
        self.assertIsNone(self.client.ready())
        self.send(self.manifest(), self.zip)
        self.assertEqual(self.client.check(), "ready")
        self.assertEqual(self.client.ready().archive.read_bytes(), self.zip)

    def test_interrupted_and_corrupt_downloads_retry_without_partial_zip(self):
        for body in (self.zip[:-1], self.zip + b"!", b"!" * len(self.zip), Response(status=503),
                     Response(self.zip, **{"Content-Length": str(len(self.zip) + 1)})):
            self.send(self.manifest(), body)
            self.assertEqual(self.client.check(), "unavailable")
            self.assertIsNone(self.client.ready())
            self.assertEqual({p.name for p in self.root.iterdir()}, {"latest.json", "check.lock"})
        self.send(self.manifest(), self.zip)
        self.assertEqual(self.client.check(), "ready")

    def test_highest_signed_offer_survives_replay_and_expired_refresh(self):
        self.send(self.manifest(build="32"), self.zip[:100], self.manifest(build="31"),
                  self.manifest(build="32", sha256="0" * 64), self.manifest(build="32", issued=NOW - 1))
        for _ in range(4):
            self.assertEqual(self.client.check(), "unavailable")
        self.assertEqual(self.connect.call_count, 5)
        self.clock.return_value = NOW + 90000
        self.send(self.manifest(build="32", issued=NOW + 90000, expires=NOW + 180000), self.zip)
        self.assertEqual(self.client.check(), "ready")
        self.assertEqual(self.client.ready().build, "32")

    def test_nonblocking_concurrent_checks(self):
        self.assertTrue(self.client.automatic())
        with feed._lock(self.root):
            self.assertEqual(feed.UpdateFeed(self.root, "macos-arm64", "30").check(), "unavailable")
            self.connect.assert_not_called()
        self.send(self.manifest(), self.zip)
        self.assertEqual(self.client.check(), "ready")

    def test_https_redirects_and_no_credentials(self):
        target = "https://release-assets.githubusercontent.com/github-production-release-asset/1/a?signature=synthetic"
        self.send(Response(status=302, Location=target), self.manifest(), Response(status=307, Location=target), self.zip)
        with patch.dict(os.environ, {"HTTPS_PROXY": "https://unused.invalid"}):
            self.assertEqual(self.client.check(), "ready")
        self.assertEqual(self.urls()[1::2], [target, target])
        for call in self.connect.call_args_list:
            self.assertLessEqual(call.kwargs["timeout"], 15)
            self.assertTrue(call.kwargs["context"].check_hostname)
            self.assertEqual(call.kwargs["context"].verify_mode, ssl.CERT_REQUIRED)
        for call in self.route.request.call_args_list:
            self.assertEqual(set(call.kwargs["headers"]), {"User-Agent", "Accept"})
        self.assertEqual(self.route.close.call_count, 4)

    def test_reject_unsafe_redirects_and_overlong_response(self):
        for redirect in ("http://release-assets.githubusercontent.com/x", "https://evil.example/x",
                         "https://github.com/other/repository", "https://release-assets.githubusercontent.com.evil.example/x",
                         "https://user@objects.githubusercontent.com/x", "https://objects.githubusercontent.com:444/x",
                         "https://objects.githubusercontent.com/\r\nfoo", "//objects.githubusercontent.com/x", ""):
            before = self.connect.call_count
            self.send(Response(status=302, Location=redirect))
            self.assertEqual(self.client.check(), "unavailable")
            self.assertEqual(self.connect.call_count, before + 1)
        self.send(*[Response(status=302, Location="https://objects.githubusercontent.com/test") for _ in range(3)])
        self.assertEqual(self.client.check(), "unavailable")
        self.send(Response(self.manifest(), **{"Content-Length": str(feed._LIMIT + 1)}))
        self.assertEqual(self.client.check(), "unavailable")

    @unittest.skipIf(os.name == "nt", "Windows uses the Companion vault ACL implementation")
    def test_reject_symlink_and_nonprivate_cache(self):
        self.root.mkdir(mode=0o755)
        self.root.chmod(0o755)
        self.assertEqual(self.client.check(), "unavailable")
        self.root.chmod(0o700)
        (self.root / "automatic").symlink_to("unknown")
        self.assertFalse(self.client.automatic())
        self.assertEqual(self.client.check(), "unavailable")
        self.connect.assert_not_called()
        (self.root / "automatic").unlink()
        self.send(self.manifest(), self.zip)
        self.assertEqual(self.client.check(), "ready")
        location = self.client.ready().archive
        outside = self.root.parent / "outside.zip"
        location.rename(outside)
        location.symlink_to(outside)
        self.assertIsNone(self.client.ready())
        self.send(self.manifest())
        self.assertEqual(self.client.check(), "unavailable")
        self.assertEqual(outside.read_bytes(), self.zip)


if __name__ == "__main__":
    unittest.main()
