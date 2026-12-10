"""Synthetic and loopback-only interop coverage for the Windows Companion."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
from queue import Queue
import socket
import ssl
import threading
import unittest
from unittest.mock import patch

from cryptography.exceptions import InvalidTag

from controller.windows import host, lan, pairing, printer, relay
from controller.windows.selftest import pairing_check

ROOT = Path(__file__).resolve().parents[3]
GOLDEN = ROOT / "tests/fixtures/pairing/client/profile3-golden.json"
PRINTER = {"host": "192.168.43.22", "serial": "ABC123456789", "name": "Synthetic printer", "access_code": "test-only"}


class PairingTests(unittest.TestCase):
    def test_existing_client_vectors(self):
        golden = json.loads(GOLDEN.read_bytes())
        inputs, pake = golden["inputs"], golden["pake"]
        session = inputs["session"]
        bodies = [golden["wire"][name].encode() for name in ("p1_hello", "p2_challenge", "p3_client_proof", "p4_offer")]
        keys = pairing.direction_keys(bytes.fromhex(inputs["reply_key"]), session, bodies,
                                      bytes.fromhex(pake["server_proof"]), bytes.fromhex(pake["offer_tag"]))
        self.assertEqual(keys[0].hex(), golden["layer"]["k_ipad_to_mac"])
        self.assertEqual(keys[1].hex(), golden["layer"]["k_mac_to_ipad"])
        for row in golden["records"]:
            key = keys[row["direction"] == "mac_to_ipad"]
            plain = golden["plaintexts"][row["name"]].encode()
            box = bytes.fromhex(row["box"])
            self.assertEqual(pairing.seal(key, session, row["type"], row["seq"], plain), box)
            self.assertEqual(pairing.open_record(key, session, row["type"], row["seq"], box), plain)
            with self.assertRaises(InvalidTag):
                pairing.open_record(key, session, row["type"], row["seq"] + 1, box)
        selected, confirm = pairing.handoff(golden["plaintexts"]["handoff"].encode(), session)
        self.assertEqual(selected, inputs["handoff_printer"])
        self.assertFalse(confirm)

    def test_one_code_exchange_with_production_c_client(self):
        native = os.environ.get("STUDIO_TEST_PAKE")
        if not native:
            self.skipTest("production PAKE library not specified")
        pairing_check(native)

    def test_attempt_limit_retires_invitation(self):
        native = os.environ.get("STUDIO_TEST_PAKE")
        if not native:
            self.skipTest("production PAKE library not specified")
        port, events = Queue(), Queue()

        @contextmanager
        def advertise(value, _props):
            port.put(value)
            yield

        def forbidden(*args):
            self.fail("unauthenticated connection reached the handler")

        invite = pairing.Invitation(pairing.Pake(native), "a" * 64, None, "Test PC", advertise,
                                    forbidden, lambda name, value: events.put((name, value)))
        local = threading.Thread(target=invite.run, kwargs={"bind": "127.0.0.1", "allow_peer": lambda _: True})
        local.start()
        try:
            address = ("127.0.0.1", port.get(timeout=5))
            self.assertEqual(events.get(timeout=5)[0], "code")
            for _ in range(3):
                with socket.create_connection(address, 5) as peer:
                    peer.sendall(pairing.frame(b"{}"))
                    self.assertEqual(peer.recv(1), b"")
            self.assertEqual(events.get(timeout=5), ("failure", "code_used"))
            self.assertEqual(events.get(timeout=5), ("closed", None))
        finally:
            invite.cancel()
            local.join(5)


class HostTests(unittest.TestCase):
    def test_controller_and_pairing_dns_sd_types_fit_the_service_label_limit(self):
        from zeroconf import service_type_name
        for kind in (lan.CONTROLLER_SERVICE, pairing.SERVICE):
            with self.subTest(kind=kind):
                self.assertEqual(service_type_name("companion." + kind, strict=True), kind)

    def test_bundle_preserves_shared_identity(self):
        identity = host.new_identity()
        state = dict(identity, printer=PRINTER,
                     activation={"proxy_host": "relay.example.test", "app_username": "synthetic-app-user",
                                 "app_secret": "d" * 64})
        bundle = json.loads(host.setup_data(state))
        self.assertEqual(bundle["kind"], "studio_setup")
        self.assertEqual(bundle["printer"], PRINTER)
        pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(bundle["controller"]["certificate_pem"])).hexdigest()
        self.assertEqual(bundle["controller"]["certificate_sha256"], pin)
        self.assertEqual(bundle["remote"]["controller_certificate_sha256"], pin)
        self.assertEqual(bundle["remote"]["controller_address"], bundle["controller"]["address"])
        self.assertNotIn("PRIVATE KEY", host.setup_data(state).decode())

    def test_only_mobile_setup_disclosure_counts_until_authenticated_class_arrives(self):
        state = dict(host.new_identity(), printer=PRINTER,
                     activation={"proxy_host": "relay.example.test", "app_username": "synthetic-app-user",
                                 "app_secret": "d" * 64})
        class MemoryVault(dict):
            def read(self, name):
                return self.get(name)
            def write(self, name, value):
                self[name] = value
        vault = MemoryVault(installation=state)
        instance = host.Host(vault, None, lambda *_: None)
        self.assertEqual(instance.saved_device_classes(), set())
        instance.ready.set()
        with patch.object(instance, "start"), patch.object(instance, "controller_healthy", return_value=True):
            args = (None, False, lambda *_: None, threading.Event())
            instance.configure(*args)  # Manual setup on the PC.
            self.assertEqual(vault["installation"]["mobile_setup_count"], 0)
            with patch.object(instance, "controller_healthy", return_value=False):
                with self.assertRaises(pairing.PairingError):
                    instance.configure(*args, mobile_handoff=True)
            self.assertEqual(vault["installation"]["mobile_setup_count"], 0)
            instance.configure(*args, mobile_handoff=True)
            self.assertEqual(vault["installation"]["mobile_setup_count"], 1)
            self.assertIs(instance.identity, state)
            self.assertEqual(instance.saved_device_classes(), set())
            instance.configure(*args, mobile_handoff=True)
            instance.configure(*args, mobile_handoff=True)
            self.assertEqual(vault["installation"]["mobile_setup_count"], 2)
        restarted = host.Host(vault, None, lambda *_: None)
        self.assertEqual(restarted.identity["mobile_setup_count"], 2)
        restarted.revoke_devices()
        self.assertEqual(vault["installation"]["mobile_setup_count"], 0)

    def test_sign_out_rotates_both_device_credentials_without_switching_printer(self):
        previous = dict(host.new_identity(), printer=PRINTER)

        class Vault:
            def __init__(self, state):
                self.state = state

            def read(self, name):
                self.assert_installation(name)
                return self.state

            def write(self, name, value):
                self.assert_installation(name)
                self.state = value

            @staticmethod
            def assert_installation(name):
                if name != "installation":
                    raise AssertionError()

        vault = Vault(previous)
        instance = host.Host(vault, None, lambda *_: None)
        instance.revoke_devices()
        self.assertNotEqual(previous["token"], vault.state["token"])
        self.assertNotEqual(previous["gateway_secret"], vault.state["gateway_secret"])
        self.assertEqual(previous["certificate_pin"], vault.state["certificate_pin"])
        self.assertEqual(previous["printer"], vault.state["printer"])

    def test_enroll_checks_derived_route_and_never_sends_secrets(self):
        class MemoryVault:
            data = {}
            read = lambda self, name: self.data.get(name)
            remove = lambda self, name: self.data.pop(name, None)

            def write(self, name, value):
                self.data[name] = value

        challenge = bytes(range(48))
        route = relay.route_for(challenge)

        def fake_request(_host, method, path, payload=None):
            self.assertEqual(path, "/studio/v3/enroll")
            if method == "GET":
                return 200, pairing.canonical({"challenge": relay.url_b64(challenge), "difficulty": 16, "expires_in": 120,
                                                "kind": "studio_enroll_challenge", "schema_version": 1})
            params = json.loads(payload)
            pending = storage.read("pending")
            for role in ("app", "host"):
                secret = pending[role + "_secret"]
                self.assertEqual(params[role + "_verifier"], relay.verifier(role, secret))
                self.assertNotIn(secret, payload.decode())
            work = relay.url_unb64(params["work"], 16)
            candidate = hashlib.sha256(b"studio-relay/3/enroll-work" + challenge + work
                                       + (params["app_verifier"] + params["host_verifier"]).encode()).digest()
            self.assertEqual(candidate[:2], b"\0\0")
            return 201, pairing.canonical({"kind": "studio_relay_route", "schema_version": 1, "route": route,
                                            "idle_expiry_days": 30, "app_username": "sr3a-" + route,
                                            "host_username": "sr3h-" + route})

        storage = MemoryVault()
        activation = relay.enroll(storage, "relay.example.test", threading.Event(), request=fake_request)
        self.assertEqual(activation["app_username"], "sr3a-" + route)
        self.assertEqual(activation["remote_protocol"], 3)
        # Resume a pending enrollment produced by an earlier Windows preview.
        storage.data["pending"]["work"] = relay.url_b64(bytes(8))
        recovered = relay.enroll(storage, "relay.example.test", threading.Event(), request=fake_request)
        self.assertEqual(recovered["app_secret"], activation["app_secret"])
        self.assertEqual(recovered["host_secret"], activation["host_secret"])

    def test_ssdp_uses_verified_socket_source_as_candidate(self):
        sample = (b"NOTIFY * HTTP/1.1\r\nNT: urn:bambulab-com:device:3dprinter:1\r\n"
                  b"USN: ABC123456789\r\nLocation: 192.168.0.99\r\nDevName.bambu.com: Test Printer\r\n\r\n")
        self.assertEqual(printer.discovery_record(sample, "192.168.0.10"),
                         {"host": "192.168.0.10", "serial": "ABC123456789", "name": "Test Printer"})
        self.assertIsNone(printer.discovery_record(sample, "203.0.113.1"))
        self.assertIsNone(printer.discovery_record(sample + b"USN: DIFFERENTSERIAL\r\n", "192.168.0.10"))

    def test_report_packets_and_allowlisted_query_surface(self):
        sender, receiver = socket.socketpair()
        with sender, receiver:
            serial = PRINTER["serial"]
            printer.request_status(sender, serial, 1, include_version=True)
            topic = printer.wire_string("device/" + serial + "/request")
            packets = [printer.read_packet(receiver, 1) for _ in range(2)]
            self.assertEqual(packets, [
                (0x30, topic + b'{"pushing":{"command":"pushall","push_target":1,"sequence_id":"1","version":1}}'),
                (0x30, topic + b'{"info":{"command":"get_version","sequence_id":"2"}}'),
            ])
            topic = printer.wire_string("device/" + serial + "/report")
            payload = b'{"print":{"command":"push_status","gcode_state":"IDLE"}}'
            sender.sendall(printer.packet(0x32, topic + b"\0\x10" + payload))
            self.assertEqual(printer.receive_report(receiver, serial), payload)
            self.assertEqual(printer.read_packet(sender, 1), (0x40, b"\0\x10"))
            for header in (0x33, 0x3a):
                sender.sendall(printer.packet(header, topic + b"\0\x11" + payload))
                self.assertIsNone(printer.receive_report(receiver, serial, fresh_only=True))
                self.assertEqual(printer.read_packet(sender, 1), (0x40, b"\0\x11"))


if __name__ == "__main__":
    unittest.main()
