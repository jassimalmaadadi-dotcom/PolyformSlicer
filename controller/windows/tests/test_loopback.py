"""Network qualification using ephemeral loopback peers and synthetic certificates."""
import asyncio
from contextlib import ExitStack, contextmanager, suppress
from datetime import datetime, timedelta, timezone
from http.client import HTTPSConnection
import hashlib
import json
import os
from pathlib import Path
from queue import Queue
import socket
import ssl
import tempfile
import threading
import unittest
import uuid
from unittest.mock import patch

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from controller.further_printers import primary_member
from controller.remote_access import Gateway, credentials
from controller.remote_gateway_tls import PairingV3, StreamPair, TLSStream, client_context, connect_request, open_v3
from controller.server.native_server import NativeControllerService
from controller.windows import host, printer, relay
from controller.windows.destinations import FurtherPrinterStore
from controller.windows.selftest import PRINTER
from controller.windows.vault import Vault as WindowsVault


def identity(chain_path, key_path, serial):
    now = datetime.now(timezone.utc)
    root_key = ec.generate_private_key(ec.SECP256R1())
    leaf_key = ec.generate_private_key(ec.SECP256R1())
    root_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Synthetic local root")])
    leaf_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, serial)])

    def make(subject, issuer, pubkey, *, ca):
        return (x509.CertificateBuilder().subject_name(subject).issuer_name(issuer)
                .public_key(pubkey).serial_number(x509.random_serial_number())
                .not_valid_before(now - timedelta(days=1)).not_valid_after(now + timedelta(days=1))
                .add_extension(x509.BasicConstraints(ca, 0 if ca else None), True))

    root = make(root_name, root_name, root_key.public_key(), ca=True).sign(root_key, hashes.SHA256())
    leaf = (make(leaf_name, root_name, leaf_key.public_key(), ca=False)
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(serial)]), False)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), False)
            .sign(root_key, hashes.SHA256()))
    chain_path.write_bytes(leaf.public_bytes(serialization.Encoding.PEM))
    key_path.write_bytes(leaf_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                               serialization.NoEncryption()))
    return root


@contextmanager
def temporary_tls(serial, handler):
    with tempfile.TemporaryDirectory() as directory:
        item = Path(directory)
        chain, key = item / "certificate.pem", item / "key.pem"
        root = identity(chain, key, serial)
        server_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server_tls.load_cert_chain(chain, key)
        client_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        client_tls.check_hostname = False
        client_tls.load_verify_locations(cadata=root.public_bytes(serialization.Encoding.PEM).decode("ascii"))
        errors = Queue()

        def serve(listener):
            try:
                raw, _ = listener.accept()
                with raw:
                    raw.settimeout(5)
                    with server_tls.wrap_socket(raw, server_side=True) as session:
                        handler(session)
            except BaseException as error:
                errors.put(error)

        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listener.settimeout(5)
            thread = threading.Thread(target=serve, args=(listener,), daemon=True)
            thread.start()
            try:
                yield listener.getsockname(), client_tls, [root.public_bytes(serialization.Encoding.DER)]
            finally:
                thread.join(6)
                if not errors.empty():
                    raise errors.get()


class PrinterLoopbackTests(unittest.TestCase):
    def test_scoped_v1_certificate_profile(self):
        fixtures = Path(__file__).resolve().parents[3] / "Studio/Tests/TrustFixtures"
        def der(name):
            return (fixtures / ("scoped-" + name + ".der")).read_bytes()
        allowed, other = der("allowed"), der("other-trusted")
        anchors = [allowed, other]
        # The socket supplies an OpenSSL-verified path. Exercise the extra profile
        # restrictions independently, with the fixture clock fixed inside its validity.
        at = datetime(2026, 12, 7, 10, 26, 39, tzinfo=timezone.utc)
        serial = "TESTH2C123456789"
        with patch.object(printer, "datetime") as clock:
            clock.now.return_value = at
            with self.assertRaises(printer.PrinterIdentityRejected):
                printer.verify_chain([der("v1-direct"), allowed], serial, anchors)
            with patch.object(printer, "LEGACY_ISSUER_SHA256", hashlib.sha256(allowed).hexdigest()):
                printer.verify_chain([der("v1-direct"), allowed], serial, anchors)
                printer.verify_chain([der("v3-normal-other"), other], serial, anchors)
                for path, ident, roots, offset in [
                    (["v1-other-direct", "other-trusted"], serial, anchors, 0),
                    (["v1-via-intermediate", "intermediate", "allowed"], serial, anchors, 0),
                    (["v1-via-v1-intermediate", "v1-intermediate", "allowed"], serial, anchors, 0),
                    (["v3-missing-basic-allowed", "allowed"], serial, anchors, 0),
                    (["v1-direct", "allowed"], serial.lower(), anchors, 0),
                    (["v1-direct", "allowed"], serial, [other], 0),
                    (["v1-direct"], serial, [der("v1-direct")], 0),
                    (["v1-direct", "allowed"], serial, anchors, -10),
                    (["v1-direct", "allowed"], serial, anchors, 90),
                ]:
                    with self.subTest(profile=path, days=offset), self.assertRaises(printer.PrinterIdentityRejected):
                        clock.now.return_value = at + timedelta(days=offset)
                        printer.verify_chain([der(name) for name in path], ident, roots)

    @unittest.skipUnless(hasattr(ssl.SSLSocket, "get_verified_chain"), "requires the shipped Python 3.13 TLS inspection API")
    def test_mqtt_vault_code_only_after_exact_verified_serial(self):
        def device(sock):
            message, payload = printer.read_packet(sock, 5)
            self.assertEqual(message, 0x10)
            self.assertTrue(payload.endswith(printer.wire_string("bblp") + printer.wire_string(PRINTER["access_code"])))
            sock.sendall(b"\x20\x02\0\0")
            message, payload = printer.read_packet(sock, 5)
            self.assertEqual(message, 0x82)
            self.assertIn(PRINTER["serial"].encode(), payload)
            sock.sendall(b"\x90\x03\0\x01\x01")
            self.assertEqual(printer.read_packet(sock, 5), (0xe0, b""))

        with temporary_tls(PRINTER["serial"], device) as (address, tls, roots):
            with printer.mqtt_session(PRINTER, None, dial=lambda _to, timeout: socket.create_connection(address, timeout),
                                      tls=lambda _path: (tls, roots)):
                pass

        def no_login(sock):
            with suppress(ConnectionResetError, BrokenPipeError):
                self.assertEqual(sock.recv(1), b"")

        with temporary_tls("WRONG12345678", no_login) as (address, tls, roots):
            with self.assertRaises(printer.PrinterUnavailable):
                with printer.mqtt_session(PRINTER, None, dial=lambda _to, timeout: socket.create_connection(address, timeout),
                                          tls=lambda _path: (tls, roots)):
                    self.fail("mismatched certificate reached printer login")

    def test_existing_https_handler_checks_controller_bearer(self):
        state = host.new_identity()
        with tempfile.TemporaryDirectory() as raw_path:
            path = Path(raw_path).resolve(strict=True)
            cert, key = path / "cert.pem", path / "key.pem"
            cert.write_text(state["certificate"])
            key.write_text(state["key"])
            service_class = host.WindowsControllerService if os.name == "nt" else NativeControllerService
            service = service_class(path / "state", state["controller_id"])
            try:
                with host.WindowsHTTPServer(("127.0.0.1", 0), service, state["token"], cert, key) as server:
                    serving = threading.Thread(target=server.serve_forever)
                    serving.start()
                    try:
                        trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
                        trust.load_verify_locations(cafile=cert)
                        use = HTTPSConnection("127.0.0.1", server.server_port, context=trust)
                        with self.subTest(authorized=False):
                            use.request("GET", "/v1/health")
                            response = use.getresponse()
                            self.assertEqual(response.status, 401)
                            response.read()
                        with self.subTest(authorized=True):
                            use.request("GET", "/v1/health", headers={"Authorization": "Bearer " + state["token"]})
                            response = use.getresponse()
                            self.assertEqual(response.status, 200)
                            self.assertEqual(json.loads(response.read())["controller_id"], state["controller_id"])
                        server.RequestHandlerClass = host.HealthOnly
                        with patch.object(host, "PORT", server.server_port):
                            self.assertTrue(host.Host.controller_healthy(state, expected_release=service.health()["companion_build"]))
                            self.assertFalse(host.Host.controller_healthy(state, expected_release={"build_id": "old"}))
                            self.assertFalse(host.Host.controller_healthy(dict(state, controller_id="different")))
                        for verb, route in (("GET", "/v1/status"), ("POST", "/v1/lan-prints"),
                                            ("PUT", "/v1/artifacts"), ("DELETE", "/v1/health")):
                            use.request(verb, route, headers={"Authorization": "Bearer " + state["token"]})
                            response = use.getresponse()
                            self.assertEqual(response.status, 503)
                            response.read()
                        use.close()
                    finally:
                        server.shutdown()
                        serving.join(5)
            finally:
                service.close()


    def test_installed_host_exposes_wired_job_and_storage_contracts(self):
        from controller.server.lan_print import LanPrintJobs
        from controller.server.printer_storage import PrinterStorageOperations
        from controller.windows import jobs

        state = dict(host.new_identity(), printer=PRINTER, activation={"synthetic": True})
        with tempfile.TemporaryDirectory() as raw_path:
            root = Path(raw_path).resolve(strict=True)

            class FixtureVault:
                def __init__(self):
                    self.root = root
                    self.records = {"installation": state}

                def read(self, name):
                    return self.records.get(name)

                def write(self, name, value):
                    self.records[name] = value

                @contextmanager
                def materialize_certificate(self, pem, private_key):
                    cert, key = root / "cert.pem", root / "key.pem"
                    cert.write_text(pem)
                    key.write_text(private_key)
                    try:
                        yield cert, key
                    finally:
                        cert.unlink()
                        key.unlink()

            address = Queue()

            class LoopbackHTTPServer(host.WindowsHTTPServer):
                def __init__(self, _bind, *args, **kwargs):
                    super().__init__(("127.0.0.1", 0), *args, **kwargs)
                    address.put(self.server_port)

            @contextmanager
            def no_discovery(*args):
                yield

            destinations = Queue()

            async def no_relay(_state, _tls, _cancelled, notify, *, additional_targets, mobile_connections, update_gate):
                self.assertIsInstance(update_gate, host.ActivityGate)
                destinations.put((additional_targets, mobile_connections))
                notify(False, False)

            with (ExitStack() as platform_fixtures,
                  patch.object(host, "WindowsHTTPServer", LoopbackHTTPServer),
                  patch.object(host.lan, "advertise", no_discovery),
                  patch.object(host.relay, "run_carrier", no_relay),
                  patch.object(host.printer, "reports", lambda *_: None)):
                if os.name == "nt":
                    vault = WindowsVault(root / "vault")
                    vault.write("installation", state)
                else:
                    vault = FixtureVault()
                    platform_fixtures.enter_context(patch.object(host, "WindowsControllerService", NativeControllerService))
                    normal_attach = jobs.attach
                    platform_fixtures.enter_context(patch.object(
                        jobs, "attach", lambda *args, **kwargs: normal_attach(
                            *args, **kwargs, ledgers=(LanPrintJobs, PrinterStorageOperations))))

                failures = []
                fleet_visible = threading.Event()

                def notify(event, value):
                    if event == "printer_fleet" and value and value["devices"]:
                        fleet_visible.set()
                    if event == "failure":
                        failures.append(value)

                companion = host.Host(vault, None, notify)
                companion.start()
                try:
                    self.assertTrue(companion.ready.wait(5), failures)
                    port = address.get(timeout=5)
                    trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
                    trust.load_verify_locations(cadata=state["certificate"])
                    connection = HTTPSConnection("127.0.0.1", port, context=trust)
                    try:
                        additional_targets, relay_presence = destinations.get(timeout=5)
                        api = "/v1/remote/printers"
                        extra = "192.168.43.23"
                        auth = {"Authorization": "Bearer " + state["token"], "Content-Type": "application/json"}

                        def request(method, path, body=None, headers=None):
                            payload = json.dumps(body).encode() if body is not None else None
                            connection.request(method, path, body=payload, headers=headers or {})
                            response = connection.getresponse()
                            return response.status, json.loads(response.read())

                        tagged = {**auth, "X-Polyform-Device-Class": "ipad",
                                  "X-Polyform-Mobile-Session": "34ccd530-496b-4d0d-8a21-054f37de28e7"}
                        code, live = request("GET", "/v1/status", headers=tagged)
                        self.assertEqual(code, 200)
                        self.assertEqual(live["mobile_connections"], relay_presence.snapshot())
                        self.assertEqual(relay_presence.snapshot()["ipad"]["state"], "connected")
                        self.assertEqual(relay_presence.snapshot()["iphone"]["state"], "unreported")

                        code, status = request("GET", "/v1/status", headers=auth)
                        self.assertEqual(code, 200)
                        self.assertIsInstance(status["lan_print"], dict)
                        self.assertIsInstance(status["printer_storage"], dict)
                        self.assertTrue(status["native_companion"]["further_printers"])
                        if os.name == "nt":
                            self.assertEqual(status["native_companion"]["platform"], "windows")

                        document = {"schema_version": 1, "hosts": [extra]}
                        self.assertEqual(request("GET", api)[0], 401)
                        self.assertEqual(request("PUT", api, document, {"Content-Type": "application/json"})[0], 401)
                        self.assertEqual(additional_targets(), set())
                        self.assertEqual(request("PUT", api, document, auth), (200, document))
                        self.assertEqual(request("GET", api, headers=auth), (200, document))
                        self.assertEqual(additional_targets(), {(extra, 322), (extra, 8883)})

                        for invalid in ({"schema_version": 1, "hosts": ["127.0.0.1"]},
                                        {"schema_version": True, "hosts": [extra]},
                                        {"schema_version": 1, "hosts": [extra], "access_code": "synthetic-only"}):
                            self.assertEqual(request("PUT", api, invalid, auth)[0], 400)
                        self.assertEqual(request("GET", api, headers=auth), (200, document))
                        empty = {"schema_version": 1, "hosts": []}
                        self.assertEqual(request("PUT", api, empty, auth), (200, empty))
                        self.assertEqual(additional_targets(), {(extra, 322), (extra, 8883)})
                        # An old unscoped app can register, but cannot erase another device.
                        first = primary_member(PRINTER["serial"], PRINTER["host"], PRINTER["name"])
                        second = primary_member("EXTRAUNIT12345", "192.168.43.24", "Second printer")
                        publish = {"schema_version": 1, "controller_session_id": status["session_id"],
                                   "device_class": "iphone", "session_id": str(uuid.uuid4()),
                                   "installation_id": str(uuid.uuid4()), "revision": 1,
                                   "printers": [first, second], "selected_printer_id": second["id"],
                                   "observations": [{"id": second["id"], "state": "paused", "age_seconds": 0}]}
                        self.assertEqual(request("PUT", "/v1/remote/fleet", publish, auth),
                                         (200, {"schema_version": 1, "accepted": True}))
                        fleet = request("GET", "/v1/status", headers=auth)[1]["printer_fleet"]
                        self.assertEqual(len(fleet["printers"]), 3)
                        self.assertEqual(fleet["devices"][0]["selected_printer_id"], second["id"])
                        self.assertEqual({p["id"]: p["state"] for p in fleet["printers"]}[second["id"]], "paused")
                        self.assertTrue(fleet_visible.wait(3), "The Windows dashboard gets the service snapshot")
                        self.assertEqual(set(fleet["paired_devices"]), {"ipad", "iphone"})
                        self.assertTrue(fleet["pairing_history_complete"])
                        self.assertEqual(additional_targets(), {(h, p) for h in (extra, second["host"]) for p in (322, 8883)})
                        self.assertEqual(companion.identity["printer"], PRINTER)
                    finally:
                        connection.close()
                finally:
                    self.assertTrue(companion.stop())
                restarted = host.Host(vault, None, notify)
                self.assertEqual(restarted.saved_device_classes(), {"ipad", "iphone"})
                restarted.revoke_devices()
                self.assertEqual(restarted.saved_device_classes(), set())


class RelayLoopbackTests(unittest.IsolatedAsyncioTestCase):
    async def test_pinned_relay_preserves_camera_bytes_and_blocks_other_targets(self):
        state = dict(host.new_identity(), printer=PRINTER, activation={"proxy_host": "relay.example.test",
                      "host_username": "synthetic-host-user", "host_secret": "d" * 64})
        pin = state["certificate_pin"]
        gateway_pair = PairingV3(
            "synthetic-app-user", "c" * 64, state["gateway_user"], state["gateway_secret"], pin
        )
        class Vault:
            record = None

            def read(self, _name):
                return self.record

            def write(self, _name, value):
                self.record = value

        further = FurtherPrinterStore(Vault(), state["gateway_secret"], threading.RLock(), active=lambda: True)
        secondary = "192.168.43.23"
        stop = threading.Event()
        calls = []
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cert, key = root / "cert.pem", root / "key.pem"
            cert.write_text(state["certificate"])
            key.write_text(state["key"])
            context = relay.relay_context(cert, key)
            trust = client_context(cert)
            camera_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            camera_tls.load_cert_chain(cert, key)
            camera_trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            camera_trust.load_verify_locations(cafile=cert)

            async def stream_camera(reader, writer):
                try:
                    raw = await reader.readexactly(4)
                    writer.write(raw + b"\x01")
                    await writer.drain()
                finally:
                    writer.close()
                    with suppress(ConnectionResetError, ssl.SSLError):
                        await writer.wait_closed()

            async with await asyncio.start_server(stream_camera, "127.0.0.1", 0, ssl=camera_tls) as local_camera:
                async def dial(address, port):
                    calls.append((address, port))
                    return await asyncio.open_connection("127.0.0.1", local_camera.sockets[0].getsockname()[1])

                class Connector:
                    ready_carriers = 0
                    route_gone = False

                    def __init__(self, endpoint, authorization, local):
                        self.endpoint, self.authorization, self.local = endpoint, authorization, local

                    async def run(self):
                        try:
                            outer.assertEqual(self.endpoint, "wss://relay.example.test/studio/v3/host")
                            outer.assertEqual(self.authorization.encode(), credentials("synthetic-host-user", "d" * 64))
                            await self.check(PRINTER["host"], 322, b"200")
                            await self.check(secondary, 322, b"403")
                            further.write([secondary])
                            await self.check(secondary, 322, b"200")
                            await self.check(secondary, 8883, b"200")
                            await self.check(secondary, 990, b"403")
                            further.write([])
                            await self.check(secondary, 322, b"403")
                            await self.check(PRINTER["host"], 322, b"200")
                        finally:
                            stop.set()

                    async def check(self, address, port, status):
                        reader, writer = await asyncio.open_connection("127.0.0.1", self.local)
                        stream = await open_v3(StreamPair(reader, writer), trust, gateway_pair, hostname=state["hostname"])
                        try:
                            stream.write(connect_request(gateway_pair, f"{address}:{port}"))
                            await stream.drain()
                            header = await stream.readuntil(b"\r\n\r\n")
                            outer.assertEqual(header.split()[1], status)
                            if status == b"200":
                                nested = TLSStream(stream, camera_trust, hostname=state["hostname"], require_alpn=False)
                                await nested.handshake()
                                nested.write(b"test")
                                await nested.drain()
                                outer.assertEqual(await nested.readexactly(5), b"test\x01")
                        finally:
                            stream.close()
                            await stream.wait_closed()

                outer = self
                await asyncio.wait_for(relay.run_carrier(state, context, stop, lambda *_: None,
                    additional_targets=further.targets, connector_factory=Connector,
                    gateway_factory=lambda *args, **kwargs: Gateway(*args, **kwargs, dial=dial)), 12)
                self.assertEqual(calls, [(PRINTER["host"], 322), (secondary, 322), (secondary, 8883), (PRINTER["host"], 322)])


if __name__ == "__main__":
    unittest.main()
