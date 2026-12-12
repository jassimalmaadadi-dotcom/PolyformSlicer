"""Windows host for Studio's v3 Bonjour, PAKE and sealed handoff contract."""
from concurrent.futures import ThreadPoolExecutor, TimeoutError
import base64
import ctypes
import hashlib
import json
import re
import secrets
import select
import socket
import threading
import time
import unicodedata

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

SUITE = "SRP6a3072-SHA1/HKDF-SHA256/AES256GCM"
DOMAIN = b"POLYFORM.STUDIO.PAIR/3/"
SERVICE = "_studio-pair._tcp.local."
PRIVATE_RANGES = ("10.", "192.168.")
MAX_SETUP = 196608
RECEIPT = {"kind": "studio_pair_received", "schema_version": 1}


class PairingError(ValueError):
    pass


def private_ip(host):
    if not isinstance(host, str):
        return False
    try:
        parts = socket.inet_aton(host)
    except OSError:
        return False
    return socket.inet_ntoa(parts) == host and (
        host.startswith(PRIVATE_RANGES) or parts[0] == 172 and 16 <= parts[1] <= 31
    )


def canonical(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode()


def object_of(body, keys):
    try:
        value = json.loads(body.decode("utf-8"))
        if type(value) is dict and set(value) == set(keys) and canonical(value) == body:
            return value
    except (ValueError, TypeError, RecursionError):
        pass
    raise PairingError("invalid_message")


def b64(data):
    return base64.b64encode(data).decode("ascii")


def unb64(value, *, size=None, maximum=None):
    if type(value) is not str:
        raise PairingError("invalid_encoding")
    decoded = base64.b64decode(value, validate=True)
    if b64(decoded) != value or (size is not None and len(decoded) != size) or (
        maximum is not None and len(decoded) > maximum
    ):
        raise PairingError("invalid_encoding")
    return decoded


def packet(session, kind, **fields):
    return canonical({"id": session, "suite": SUITE, "type": kind, "v": 3, **fields})


def parse(body, session, kind, *fields):
    value = object_of(body, ("id", "suite", "type", "v", *fields))
    if type(value["v"]) is not int or (value["id"], value["suite"], value["type"], value["v"]) != (
        session, SUITE, kind, 3
    ):
        raise PairingError("invalid_packet")
    return value


def frame(body):
    return len(body).to_bytes(4, "big") + body


def exact(sock, count, deadline=None):
    buffer = bytearray()
    while len(buffer) < count:
        if deadline is not None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError()
            sock.settimeout(remaining)
        block = sock.recv(count - len(buffer))
        if not block:
            raise EOFError()
        buffer.extend(block)
    return bytes(buffer)


def receive(sock, limit, timeout):
    deadline = time.monotonic() + timeout
    size = int.from_bytes(exact(sock, 4, deadline), "big")
    if not 0 < size <= limit:
        raise PairingError("packet_size")
    return exact(sock, size, deadline)


def direction_keys(reply, session, bodies, proof, tag):
    wire = hashlib.sha256(b"".join(map(frame, bodies))).digest()
    binding = hashlib.sha256(DOMAIN + b"bind" + bytes.fromhex(session) + wire + proof + tag).digest()
    return tuple(
        HKDF(hashes.SHA256(), 32, binding, DOMAIN + label).derive(reply)
        for label in (b"ipad-to-mac", b"mac-to-ipad")
    )


def record_parameters(session, kind, seq):
    counter = seq.to_bytes(8, "big")
    aad = DOMAIN + b"record\0" + kind.encode() + b"\0" + session.encode() + b"\0" + counter
    return bytes(4) + counter, aad


def seal(key, session, kind, seq, plaintext):
    nonce, aad = record_parameters(session, kind, seq)
    return AESGCM(key).encrypt(nonce, plaintext, aad)


def open_record(key, session, kind, seq, ciphertext):
    nonce, aad = record_parameters(session, kind, seq)
    return AESGCM(key).decrypt(nonce, ciphertext, aad)


def valid_printer(printer):
    if type(printer) is not dict or set(printer) != {"name", "host", "serial", "access_code"}:
        return False
    name, serial, code = (printer[k] for k in ("name", "serial", "access_code"))
    return (
        type(name) is str and 0 < len(name) <= 80 and name.strip() == name
        and all(unicodedata.category(ch) not in ("Cc", "Cf") for ch in name)
        and private_ip(printer["host"]) and type(serial) is str
        and bool(re.fullmatch("[A-Z0-9]{10,32}", serial))
        and type(code) is str and 0 < len(code.encode()) <= 128
        and all(unicodedata.category(ch) not in ("Cc", "Cf") for ch in code)
    )


def handoff(body, session):
    value = object_of(body, ("kind", "printer", "schema_version", "session", "switch"))
    if (
        value["kind"] != "studio_printer_handoff" or value["session"] != session
        or type(value["schema_version"]) is not int or value["schema_version"] != 1
        or type(value["switch"]) is not bool
        or (value["printer"] is not None and not valid_printer(value["printer"]))
    ):
        raise PairingError("invalid_handoff")
    return value["printer"], value["switch"]


class Pake:
    """Use the same production C/OpenSSL SRP core shipped by Mac Companion."""
    def __init__(self, location):
        self.lib = ctypes.CDLL(str(location))
        pointer, length = ctypes.c_void_p, ctypes.c_size_t
        prototypes = {
            "sp_server_create": ([pointer] * 7, pointer),
            "sp_server_authenticate": ([pointer] * 2, ctypes.c_int),
            "sp_server_seal": ([pointer, pointer, length, pointer, pointer, pointer, pointer], ctypes.c_int),
            "sp_server_acknowledge": ([pointer] * 2, ctypes.c_int),
            "sp_server_free": ([pointer], None),
        }
        for name, (arguments, result) in prototypes.items():
            function = getattr(self.lib, name)
            function.argtypes, function.restype = arguments, result

    def begin(self, code, session, hello):
        salt, public, nonce = (ctypes.create_string_buffer(n) for n in (16, 384, 32))
        context = self.lib.sp_server_create(
            code.encode("ascii"), bytes.fromhex(session), unb64(hello["A"], size=384),
            unb64(hello["cn"], size=32), salt, public, nonce
        )
        if not context:
            raise PairingError("invalid_pake")
        return context, {"salt": b64(salt.raw), "B": b64(public.raw), "sn": b64(nonce.raw)}

    def offer(self, context, plaintext):
        proof, nonce, box, tag = (ctypes.create_string_buffer(n) for n in (32, 12, len(plaintext), 16))
        if not self.lib.sp_server_seal(context, plaintext, len(plaintext), proof, nonce, box, tag):
            raise PairingError("invalid_pake")
        return proof.raw, tag.raw, {"proof": b64(proof.raw), "nonce": b64(nonce.raw),
                                    "ciphertext": b64(box.raw), "tag": b64(tag.raw)}


class Invitation:
    """One LAN invitation, one in-flight proof and three attempts per display."""
    def __init__(self, pake, pin, printer_digest, name, advertise, handler, event):
        self.pake, self.pin, self.printer_digest = pake, pin, printer_digest
        self.name, self.advertise, self.handler, self.event = name, advertise, handler, event
        self.session = secrets.token_hex(16)
        self.code = f"{secrets.randbelow(1000000):06}"
        self.closed = threading.Event()
        self.claimed = False
        self.peer = None
        self.attempts = 0

    def cancel(self):
        self.closed.set()
        if self.peer is not None:
            try:
                self.peer.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def run(self, *, bind="0.0.0.0", allow_peer=private_ip):
        try:
            with socket.socket() as listener:
                listener.bind((bind, 0))
                listener.listen(3)
                listener.settimeout(0.3)
                properties = {"v": "3", "id": self.session, "name": self.name, "mac": self.pin[:16],
                              "state": "ready" if self.printer_digest else "new"}
                with self.advertise(listener.getsockname()[1], properties) as withdraw:
                    deadline = time.monotonic() + 180
                    self.event("code", (self.code, deadline))
                    while not self.closed.is_set() and self.attempts < 3 and time.monotonic() < deadline:
                        try:
                            peer, origin = listener.accept()
                        except TimeoutError:
                            continue
                        with peer:
                            if not allow_peer(origin[0]):
                                continue
                            self.attempts += 1
                            self.peer = peer
                            try:
                                self.exchange(peer, deadline, withdraw)
                                return
                            except Exception:
                                if self.claimed:
                                    self.event("failure", "pairing_interrupted")
                                    return
                            finally:
                                self.peer = None
                    if not self.closed.is_set():
                        self.event("failure", "code_used" if self.attempts else "code_expired")
        except Exception:
            if not self.closed.is_set():
                self.event("failure", "local_network")
        finally:
            self.code = ""
            self.event("closed", None)

    def exchange(self, peer, deadline, withdraw):
        session, lib = self.session, self.pake.lib
        remaining = lambda: min(15, deadline - time.monotonic())
        hello = receive(peer, 2048, remaining())
        context, fields = self.pake.begin(self.code, session, parse(hello, session, "hello", "A", "cn"))
        try:
            challenge = packet(session, "challenge", **fields)
            peer.sendall(frame(challenge))
            client_proof = receive(peer, 2048, remaining())
            proof_packet = parse(client_proof, session, "client-proof", "proof")
            if not lib.sp_server_authenticate(context, unb64(proof_packet["proof"], size=32)):
                raise PairingError("proof_rejected")
            self.claimed = True
            self.code = ""
            self.event("claimed", None)
            if withdraw is not None:
                withdraw()
            reply_key = secrets.token_bytes(32)
            offer = canonical({"accepts": ["printer"], "kind": "studio_pair_offer", "mac": {
                "certificate_sha256": self.pin, "printer_serial_sha256": self.printer_digest},
                "protocol": 3, "reply_key": b64(reply_key), "schema_version": 1, "session": session})
            proof, tag, fields = self.pake.offer(context, offer)
            sealed_offer = packet(session, "offer", **fields)
            peer.sendall(frame(sealed_offer))
            received = parse(receive(peer, 4096, 60), session, "handoff", "ack", "box")
            if not lib.sp_server_acknowledge(context, unb64(received["ack"], size=32)):
                raise PairingError("ack_rejected")
            to_host, to_device = direction_keys(reply_key, session, (hello, challenge, client_proof, sealed_offer), proof, tag)
        finally:
            lib.sp_server_free(context)
        details = open_record(to_host, session, "handoff", 1, unb64(received["box"], maximum=2048))
        printer, switch = handoff(details, session)
        self.finish(peer, printer, switch, to_host, to_device)

    def finish(self, peer, printer, switch, to_host, to_device):
        session = self.session
        stage = ["saving"]
        cancelled = threading.Event()

        def progress(value):
            stage[0] = value
            self.event("progress", value)

        def send(kind, sequence, body):
            box = b64(seal(to_device, session, kind, sequence, body))
            peer.settimeout(5)
            peer.sendall(frame(packet(session, kind, seq=sequence, box=box)))

        work = ThreadPoolExecutor(max_workers=1)
        job = work.submit(self.handler, printer, switch, progress, cancelled)
        try:
            for seq in range(1, 31):
                try:
                    setup = job.result(timeout=5)
                except TimeoutError:
                    if select.select([peer], [], [], 0)[0] or self.closed.is_set():
                        raise PairingError("peer_closed")
                    send("working", seq, canonical({"kind": "studio_pair_working", "schema_version": 1, "stage": stage[0]}))
                    continue
                except PairingError as error:
                    # Older v3 mobile clients know only the published wire reasons.
                    reason = str(error)
                    if reason in ("printer_identity_rejected", "report_access_denied"):
                        reason = "printer_unreachable"
                    send("failed", seq, canonical({"kind": "studio_pair_failed", "schema_version": 1, "reason": reason}))
                    self.event("failure", str(error))
                    return
                except Exception:
                    send("failed", seq, canonical({"kind": "studio_pair_failed", "schema_version": 1, "reason": "setup_failed"}))
                    self.event("failure", "setup_failed")
                    return
                if not 0 < len(setup) <= MAX_SETUP:
                    raise PairingError("setup_size")
                send("setup", seq, setup)
                try:
                    receipt = parse(receive(peer, 1024, 15), session, "received", "seq", "box")
                    value = open_record(to_host, session, "received", 2, unb64(receipt["box"], maximum=512))
                    if type(receipt["seq"]) is not int or receipt["seq"] != 2 or value != canonical(RECEIPT):
                        raise PairingError("receipt_invalid")
                    self.event("paired", True)
                except Exception:
                    self.event("paired", False)
                return
            raise PairingError("setup_timeout")
        finally:
            cancelled.set()
            work.shutdown(wait=False, cancel_futures=True)
