"""Packaged offline Windows qualification, operating solely on ephemeral state."""
from contextlib import contextmanager
import base64
import ctypes
import hashlib
import io
import http.client
import json
from pathlib import Path
from queue import Queue
import socket
import ssl
import sys
import tempfile
import threading
import traceback
import uuid
import zipfile

from . import pairing

PRINTER = {"host": "192.168.43.22", "serial": "ABC123456789", "name": "Synthetic printer", "access_code": "test-only"}


def _equal(actual, expected):
    if actual != expected:
        raise RuntimeError("self_test_mismatch")


def pairing_check(native):
    """Exercise the shipped C client and C server with the v3 Windows record handler."""
    pake = pairing.Pake(native)
    lib = pake.lib
    pointer = ctypes.c_void_p
    declarations = {
        "sp_client_create": ([pointer] * 4, pointer),
        "sp_client_prove": ([pointer] * 5, ctypes.c_int),
        "sp_client_open": ([pointer, pointer, pointer, pointer, ctypes.c_size_t, pointer, pointer], ctypes.c_int),
        "sp_client_acknowledgement": ([pointer] * 2, ctypes.c_int),
        "sp_client_free": ([pointer], None),
    }
    for name, (args, result) in declarations.items():
        fn = getattr(lib, name)
        fn.argtypes, fn.restype = args, result
    events, endpoint = Queue(), Queue()
    expected = b'{"kind":"synthetic_setup"}'

    @contextmanager
    def advertise(port, props):
        _equal(props["v"], "3")
        endpoint.put(port)
        yield

    def provide(selected, confirmed, progress, _cancelled):
        _equal(selected, PRINTER)
        _equal(confirmed, False)
        progress("checking")
        return expected

    invitation = pairing.Invitation(pake, "d" * 64, None, "Test PC", advertise, provide,
                                    lambda name, value: events.put((name, value)))
    worker = threading.Thread(target=invitation.run, kwargs={"bind": "127.0.0.1", "allow_peer": lambda x: x == "127.0.0.1"})
    worker.start()
    try:
        port = endpoint.get(timeout=5)
        name, (code, _) = events.get(timeout=5)
        _equal(name, "code")
        _equal(True, len(code) == 6 and code.isascii() and code.isdigit())
        session = invitation.session
        with socket.create_connection(("127.0.0.1", port), 5) as partner:
            def send(kind, **fields):
                body = pairing.packet(session, kind, **fields)
                partner.sendall(pairing.frame(body))
                return body

            public, nonce = (ctypes.create_string_buffer(n) for n in (384, 32))
            client = lib.sp_client_create(code.encode(), bytes.fromhex(session), public, nonce)
            _equal(bool(client), True)
            try:
                hello = send("hello", A=pairing.b64(public.raw), cn=pairing.b64(nonce.raw))
                challenge = pairing.receive(partner, 2048, 5)
                v = pairing.parse(challenge, session, "challenge", "B", "salt", "sn")
                proof = ctypes.create_string_buffer(32)
                _equal(True, bool(lib.sp_client_prove(client, base64.b64decode(v["salt"]), base64.b64decode(v["B"]),
                                                    base64.b64decode(v["sn"]), proof)))
                proof_packet = send("client-proof", proof=pairing.b64(proof.raw))
                offer = pairing.receive(partner, 8192, 5)
                v = pairing.parse(offer, session, "offer", "proof", "nonce", "ciphertext", "tag")
                proof, nonce, ciphertext, tag = (base64.b64decode(v[key]) for key in ("proof", "nonce", "ciphertext", "tag"))
                plaintext = ctypes.create_string_buffer(len(ciphertext))
                _equal(True, bool(lib.sp_client_open(client, proof, nonce, ciphertext, len(ciphertext), tag, plaintext)))
                fields = pairing.object_of(plaintext.raw, ("accepts", "kind", "mac", "protocol", "reply_key", "schema_version", "session"))
                _equal(fields["mac"]["certificate_sha256"], "d" * 64)
                to_host, to_device = pairing.direction_keys(base64.b64decode(fields["reply_key"]), session,
                                                            (hello, challenge, proof_packet, offer), proof, tag)
                ack = ctypes.create_string_buffer(32)
                _equal(True, bool(lib.sp_client_acknowledgement(client, ack)))
                handoff = {"kind": "studio_printer_handoff", "printer": PRINTER, "schema_version": 1,
                           "session": session, "switch": False}
                send("handoff", ack=pairing.b64(ack.raw),
                     box=pairing.b64(pairing.seal(to_host, session, "handoff", 1, pairing.canonical(handoff))))
                body = pairing.parse(pairing.receive(partner, 263168, 5), session, "setup", "seq", "box")
                _equal(pairing.open_record(to_device, session, "setup", body["seq"], base64.b64decode(body["box"])), expected)
                send("received", seq=2, box=pairing.b64(pairing.seal(to_host, session, "received", 2, pairing.canonical(pairing.RECEIPT))))
                _equal([events.get(timeout=5) for _ in range(4)], [
                    ("claimed", None), ("progress", "checking"), ("paired", True), ("closed", None)])
            finally:
                lib.sp_client_free(client)
    finally:
        invitation.cancel()
        worker.join(5)
    _equal(worker.is_alive(), False)
    _equal(invitation.code, "")


def vault_check(vault, state):
    value = {"synthetic": "synthetic_dpapi_roundtrip"}
    vault.write("offline-test", value)
    blob = (vault.root / "offline-test.dpapi").read_bytes()
    _equal(b"synthetic_dpapi_roundtrip" in blob, False)
    _equal(vault.read("offline-test"), value)
    vault.remove("offline-test")
    _equal(vault.read("offline-test"), None)
    with vault.materialize_certificate(state["certificate"], state["key"]) as (certificate, key):
        _equal(certificate.is_file(), True)
        _equal(key.is_file(), True)
    _equal(certificate.exists(), False)
    _equal(key.exists(), False)


def https_check(vault, state):
    from .host import WindowsHTTPServer
    from .state import WindowsControllerService

    service = WindowsControllerService(vault.root / "test-controller", state["controller_id"])
    try:
        with vault.materialize_certificate(state["certificate"], state["key"]) as (certificate, key):
            server = WindowsHTTPServer(("127.0.0.1", 0), service, state["token"], certificate, key)
        with server:
            worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
            worker.start()
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            ctx.load_verify_locations(cadata=state["certificate"])
            try:
                for authenticated in (False, True):
                    connection = http.client.HTTPSConnection("127.0.0.1", server.server_port, context=ctx, timeout=5)
                    try:
                        headers = {"Authorization": "Bearer " + state["token"]} if authenticated else {}
                        connection.request("GET", "/v1/health", headers=headers)
                        response = connection.getresponse()
                        body = json.loads(response.read(32768))
                        _equal(response.status, 200 if authenticated else 401)
                        if authenticated:
                            _equal(body["controller_id"], state["controller_id"])
                            _equal(body["ok"], True)
                    finally:
                        connection.close()
            finally:
                server.shutdown()
                worker.join(5)
    finally:
        service.close()


def artifact_check(vault, state):
    from .artifacts import verify_immutable
    from .state import WindowsControllerService

    output = io.BytesIO()
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("[Content_Types].xml", "<Types/>")
        archive.writestr("Metadata/plate_1.gcode", "; synthetic offline artifact check\n")
    payload = output.getvalue()
    digest = hashlib.sha256(payload).hexdigest()
    manifest = {"sha256": digest, "byte_count": len(payload)}
    identifier = str(uuid.uuid4())
    service = WindowsControllerService(vault.root / "test-artifacts", state["controller_id"], free_space_reserve_bytes=0)
    try:
        ledger = service.transfers()
        _equal(ledger.begin(identifier, manifest)["state"], "uploading")
        _equal(ledger.put(identifier, 0, digest, len(payload), io.BytesIO(payload))["committed_bytes"], len(payload))
        result = ledger.complete(identifier)
        _equal(result["state"], "completed")
        _equal(ledger.complete(identifier), result)
        artifact = service.lan_print_artifact(identifier)
        with verify_immutable(artifact["path"], digest, len(payload)) as source:
            _equal(source.read(), payload)
        _equal(service.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0], 0)
    finally:
        service.close()


def destinations_check(vault, state):
    from .destinations import FurtherPrinterStore

    stored = FurtherPrinterStore(vault, state["gateway_secret"], threading.RLock(), active=lambda: True)
    address = "192.168.44.5"
    _equal(stored.write([address]), [address])
    _equal(stored.targets(), {(address, 8883), (address, 322)})
    retired = FurtherPrinterStore(vault, hashlib.sha256(state["gateway_secret"].encode()).hexdigest(),
                                  threading.RLock(), active=lambda: True)
    _equal(retired.read(), [])


def interface_check(vault):
    import tkinter as tk

    from .app import TITLE, CompanionWindow

    root = tk.Tk()
    root.withdraw()
    try:
        window = CompanionWindow(root, vault)
        root.update_idletasks()
        _equal(window.page, "welcome")
        _equal(root.title(), f"{TITLE} {window.release}")
    finally:
        root.destroy()


def run():
    """Write a status-only report even if a Windows API check fails."""
    from .host import new_identity
    from .vault import Vault

    result = {}
    failures = {}

    def record_failure(label, error):
        result[label] = "failed"
        # Report only exception type and source location, never values, state or paths.
        frame = traceback.extract_tb(error.__traceback__)[-1]
        failures[label] = {"type": type(error).__name__, "module": Path(frame.filename).name,
                           "line": frame.lineno, "winerror": getattr(error, "winerror", None)}

    with tempfile.TemporaryDirectory(prefix="polyform-companion-check-") as directory:
        try:
            vault = Vault(Path(directory).resolve(strict=True) / "vault")
            state = new_identity()
            checks = [
                ("owner_acl_and_dpapi", lambda: vault_check(vault, state)),
                ("native_pake_and_v3_loopback", lambda: pairing_check(Path(__file__).resolve().with_name("studio-pake.dll"))),
                ("private_pinned_https", lambda: https_check(vault, state)),
                ("immutable_artifact_roundtrip", lambda: artifact_check(vault, state)),
                ("private_further_printer_routes", lambda: destinations_check(vault, state)),
                ("windows_tk_startup", lambda: interface_check(vault)),
            ]
            for label, check in checks:
                try:
                    check()
                    result[label] = "passed"
                except Exception as error:
                    record_failure(label, error)
        except Exception as error:
            record_failure("private_windows_test_environment", error)
    passed = bool(result) and all(status == "passed" for status in result.values())
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", prefix="Polyform-Slicer-Companion-self-test-",
                                     suffix=".json", delete=False) as report:
        json.dump({"status": "passed" if passed else "failed", "checks": result, "failures": failures}, report, indent=2)
        report.write("\n")
    if sys.stdout is not None:
        print(report.name)
    return 0 if passed else 1
