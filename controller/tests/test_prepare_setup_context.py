import base64
import json
import os
from pathlib import Path
import plistlib
import stat
import tempfile
import unittest
from unittest import mock

from controller import prepare_setup_context as setup
from controller import stage_companion_setup as staging

# Public synthetic certificate; the fixture's private key was discarded.
CERTIFICATE = "MIIDBTCCAe2gAwIBAgIJAPYeWqrx3ZNVMA0GCSqGSIb3DQEBCwUAMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDAeFw0yNjEwMTMwODE5NDBaFw0yNjEwMjAwODE5NDBaMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAK8f44XgAqSm0cxNBBd4eSwh2mUY1w2xT34zYVLnuf4yk7gbpoHKHa4O8LcTtuUag9Nc7AKVEeIbea753SOss6dku/pEGSvKdc7rhBedRYtbz13a9EcI3GtZcB4Rg1h/0w4/+gT4c0bHxlOVNmsvxeG5O1G3tBiyUlHI1TqV87SMHDWkTekhJJ3YlZa7N+ynVp3wouzdAZWxY6+iFTREyj9RCbez9evYcE5qaY6MEwbG/uKh3BR2U1wmACQyQf1H9aAmiowEGvzAwxGf/+aziOrxZ0Uiv+QczrfN0fG/W+KFWhBJmabUcczt+GNqmaqUM4K6fko6uOFjgWEtPWuJax0CAwEAAaNOMEwwGgYDVR0RBBMwEYIPY29udHJvbGxlci50ZXN0MBMGA1UdJQQMMAoGCCsGAQUFBwMBMAsGA1UdDwQEAwIFoDAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4IBAQB0QtSsAXX2qLGHair7NIBLkqKvU6/GZZmcs4y1nnlfIdc71blpZaoDGqVKjCXGJszU+oBnRSmX+LT9tNuw3VAKv7rlnaKkH7b9EWTit4gxeTS0S+UOCpWt8rUjjajUFMHNBTXJLBQjKt34YNrwhpjEQet54ibs48FzqWZmMNqpVz2ufEEHj/KIaPKcqyU814g0u7PSCo434R0Vdb1YnF3kXFeNVuSYIbXDoityqTfIrixfOFcNBv6ubMlKZD2JyPUskgL/TN2sOkcE6rccqDPNyawbdGmHwFw7spe/1cGn9tqaJgQxrx6Cl6YJaVnAPlLRvuEINQ0EGLrXQiUpc709"


class SetupContextTests(unittest.TestCase):
    def setUp(self):
        parent = Path(os.environ.get("STUDIO_SETUP_CONTEXT_TEST_PARENT", Path(__file__).resolve().parents[2]))
        temporary = tempfile.TemporaryDirectory(prefix="studio-setup-synthetic-", dir=parent)
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.root.chmod(0o700)
        self.serial = "SYNTHETIC123456"
        self.token = "T" * 43
        self.secret = "e" * 64
        self.host = "192.168.20.42"
        self.id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        self.pin = setup.sha(base64.b64decode(CERTIFICATE))
        self.helper = self.write("helper", b"synthetic executable; never run", 0o700)
        self.config = self.write_json("config.json", {"api_version": 1, "controller_id": self.id, "bearer_token": self.token})
        self.worker = self.write_json("worker.json", {"expectedPrinterSerial": self.serial, "printer_label": "Synthetic printer",
            "reports": {"enabled": True, "host": self.host},
            "lan_print": {"enabled": True, "executable": str(self.helper), "executable_sha256": setup.sha(self.helper.read_bytes()), "root": str(self.root)}})
        self.cert = self.write("certificate.pem", ("-----BEGIN CERTIFICATE-----\n" + CERTIFICATE + "\n-----END CERTIFICATE-----\n").encode())
        self.remote = self.write_json("remote.json", {"schema_version": 2, "proxy_host": "relay.example.test", "proxy_port": 443,
            "username": "synthetic-device-id", "secret": self.secret, "controller_address": "https://studio-mac.local:8443",
            "controller_certificate_sha256": self.pin, "printer_host": self.host, "printer_serial_sha256": setup.sha(self.serial.encode())})
        self.manifest = self.root / "manifest.json"
        self.reseal()

    def write(self, name, raw, mode=0o600):
        path = self.root / name
        path.write_bytes(raw); path.chmod(mode)
        return path

    def write_json(self, name, value):
        return self.write(name, setup.canonical(value))

    def reseal(self):
        files = {str(p): {"private": p != self.helper, "sha256": setup.sha(p.read_bytes())}
                 for p in (self.config, self.worker, self.cert, self.helper)}
        self.write_json("manifest.json", {"schema_version": 4, "controller_id": self.id, "certificate_pin": self.pin,
            "tls_host": "studio-mac.local", "port": 8443, "config": str(self.config), "worker_config": str(self.worker),
            "cert": str(self.cert), "files": files, "key": str(self.root / "DO_NOT_READ_PRIVATE_KEY"),
            "grant": str(self.root / "DO_NOT_READ_GRANT"), "state": str(self.root / "DO_NOT_READ_DATABASES")})

    def prepare(self):
        return setup.prepare(self.manifest, self.remote, self.root / "new-context")

    def test_exact_selected_sources_only_and_private_secret_free_descriptor(self):
        before = {p: p.read_bytes() for p in (self.manifest, self.config, self.worker, self.cert, self.helper, self.remote)}
        original = setup.read_file
        selected = set(before)
        def limited(path, *args, **kwargs):
            self.assertIn(Path(path), selected)
            return original(path, *args, **kwargs)
        with mock.patch.object(setup, "read_file", side_effect=limited):
            destination = self.prepare()
        self.assertEqual(stat.S_IMODE(destination.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(destination.parent.stat().st_mode), 0o700)
        raw = destination.read_bytes()
        value = json.loads(raw)
        self.assertEqual(value["kind"], "studio_companion_setup_context")
        self.assertEqual(value["schema_version"], 1)
        remote_copy = destination.parent / "Studio Remote Pairing.json"
        self.assertEqual(value["remote"], {"path": str(remote_copy), "sha256": setup.sha(before[self.remote])})
        self.assertEqual(remote_copy.read_bytes(), before[self.remote])
        self.assertEqual(stat.S_IMODE(remote_copy.stat().st_mode), 0o600)
        self.assertEqual(value["printer"]["serial"], self.serial)
        self.assertEqual(raw, setup.canonical(value))
        for secret in (self.token, self.secret, "access_code", "bearer_token"):
            self.assertNotIn(secret.encode(), raw)
        self.assertEqual(before, {p: p.read_bytes() for p in before})

    def test_changed_seal_and_helper_refuse_without_output(self):
        for path in (self.config, self.worker, self.cert, self.helper):
            with self.subTest(path=path.name):
                old = path.read_bytes()
                path.write_bytes(old + b" ")
                with self.assertRaises((setup.SetupContextError, ValueError)):
                    self.prepare()
                self.assertFalse((self.root / "new-context").exists())
                path.write_bytes(old)

    def test_resealed_wrong_pairing_serial_host_pin_and_private_permissions_refuse(self):
        original = self.remote.read_bytes()
        for key, value in (("printer_host", "192.168.20.99"), ("printer_serial_sha256", "b" * 64),
                           ("controller_certificate_sha256", "a" * 64), ("controller_address", "https://other.local:8443")):
            remote = json.loads(original); remote[key] = value
            self.remote.write_bytes(setup.canonical(remote))
            with self.assertRaises(setup.SetupContextError): self.prepare()
        self.remote.write_bytes(original)
        self.remote.chmod(0o644)
        with self.assertRaises(setup.SetupContextError): self.prepare()

    def test_duplicate_keys_symlinks_and_existing_output_refused(self):
        original = self.remote.read_bytes()
        self.remote.write_bytes(b'{"schema_version":1,' + original[1:])
        with self.assertRaises(setup.SetupContextError): self.prepare()
        self.remote.write_bytes(original)
        alias = self.root / "alias.json"; alias.symlink_to(self.remote)
        with self.assertRaises(setup.SetupContextError): setup.prepare(self.manifest, alias, self.root / "new-context")
        destination = self.prepare()
        before = destination.read_bytes()
        with self.assertRaises(setup.SetupContextError): self.prepare()
        self.assertEqual(destination.read_bytes(), before)

    def test_bad_controller_target_is_not_accepted_as_loopback(self):
        remote = json.loads(self.remote.read_bytes())
        remote["controller_address"] = "https://127.invalid:8443"
        with self.assertRaises(setup.SetupContextError):
            setup.remote_pairing(remote, remote["controller_address"], self.pin, self.host, self.serial)

    def fake_app(self):
        app = self.root / "Original.app"
        (app / "Contents" / "MacOS").mkdir(parents=True)
        exe = app / "Contents" / "MacOS" / "studio-printer-link"
        exe.write_bytes(b"synthetic candidate never run"); exe.chmod(0o700)
        info = app / "Contents" / "Info.plist"
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "org.polyform.Studio.ControllerPrinterLink",
            "CFBundleExecutable": "studio-printer-link", "CFBundleVersion": "3", "StudioFreshSetupAvailable": True}))
        return app

    def test_inactive_owner_copy_binds_context_disables_fresh_setup_and_keeps_source(self):
        original = self.fake_app()
        before = {p.relative_to(original): p.read_bytes() for p in original.rglob("*") if p.is_file()}
        context = self.root / "context" / "Studio Companion Setup.json"
        result = staging.stage_app(original, self.root / "candidate", context)
        app = Path(result["app"])
        self.assertTrue(result["requires_signing"]); self.assertFalse(result["activated"])
        self.assertFalse(context.exists())
        metadata = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
        self.assertEqual(metadata["StudioSetupContextPath"], str(context))
        self.assertIs(metadata["StudioFreshSetupAvailable"], False)
        self.assertEqual(before, {p.relative_to(original): p.read_bytes() for p in original.rglob("*") if p.is_file()})
        with self.assertRaises(setup.SetupContextError): staging.finalize(app, self.manifest, self.remote)
        # Fake final signing/sealing: bytes change, then the selected manifest
        # is updated. Neither stage helper executes the synthetic executable.
        self.helper = app / "Contents" / "MacOS" / "studio-printer-link"
        self.helper.write_bytes(b"synthetic final signed bytes; never run")
        worker = json.loads(self.worker.read_bytes())
        worker["lan_print"].update(executable=str(self.helper), executable_sha256=setup.sha(self.helper.read_bytes()))
        self.worker.write_bytes(setup.canonical(worker)); self.reseal()
        final = staging.finalize(app, self.manifest, self.remote)
        self.assertFalse(final["activated"]); self.assertFalse(final["signing_verified"])
        self.assertTrue(context.exists())
        self.assertEqual(json.loads(context.read_bytes())["helper"]["sha256"], setup.sha(self.helper.read_bytes()))
        with self.assertRaises(setup.SetupContextError): staging.finalize(app, self.manifest, self.remote)

    def test_selected_remote_copy_is_self_contained_byte_exact_and_same_authority(self):
        original = self.remote.read_bytes()
        descriptor = self.prepare()
        context = setup.object_from(descriptor.read_bytes())
        copy = Path(context["remote"]["path"])
        self.assertNotEqual(copy, self.remote)
        self.remote.unlink()  # Synthetic original disappears; selected copy remains.
        self.assertEqual(set(descriptor.parent.iterdir()), {descriptor, copy})
        self.assertEqual(setup.read_file(copy,8192),original)
        self.assertEqual(context["remote"]["sha256"],setup.sha(original))
        setup.remote_pairing(setup.object_from(copy.read_bytes()), context["controller_address"],
            context["certificate_sha256"],context["printer"]["host"],context["printer"]["serial"])
        for key in ("manifest","config","worker","certificate","helper"):
            self.assertEqual(context[key]["sha256"],setup.digest_file(context[key]["path"]))

    def test_partial_copy_failure_retains_private_evidence_without_ready_descriptor(self):
        original_open=setup.os.open
        def fail_descriptor(path,*args,**kwargs):
            if Path(path).name == "Studio Companion Setup.json": raise OSError("synthetic write failure")
            return original_open(path,*args,**kwargs)
        with mock.patch.object(setup.os,"open",side_effect=fail_descriptor),self.assertRaises(OSError): self.prepare()
        folder=self.root/"new-context";copy=folder/"Studio Remote Pairing.json"
        self.assertEqual(copy.read_bytes(),self.remote.read_bytes())
        self.assertEqual(stat.S_IMODE(folder.stat().st_mode),0o700)
        self.assertEqual(stat.S_IMODE(copy.stat().st_mode),0o600)
        self.assertFalse((folder/"Studio Companion Setup.json").exists())
        with self.assertRaisesRegex(setup.SetupContextError,"fresh_output_required"): self.prepare()
        self.assertEqual(copy.read_bytes(),self.remote.read_bytes())

    def test_fifo_reference_is_opened_nonblocking_then_rejected_as_not_regular(self):
        fifo=self.root/"malicious-saved-reference";os.mkfifo(fifo,0o600)
        original_open=setup.os.open
        def inspect_flags(path,flags,*args,**kwargs):
            self.assertTrue(flags & os.O_NONBLOCK)
            return original_open(path,flags,*args,**kwargs)
        with mock.patch.object(setup.os,"open",side_effect=inspect_flags),self.assertRaisesRegex(setup.SetupContextError,"unqualified_selected_file"):
            setup.read_file(fifo,8192)
