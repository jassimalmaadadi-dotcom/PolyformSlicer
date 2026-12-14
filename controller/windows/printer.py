"""Read-only Bambu LAN discovery and exact-serial, vendor-anchored MQTT reports."""
from contextlib import ExitStack, contextmanager
from datetime import datetime, timezone
import hashlib
import select
import socket
import ssl
import threading
import time
import uuid

from cryptography import x509
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID, SignatureAlgorithmOID

from controller.server.native_server import NativeReportSink
from controller.server.task_observation import TaskStreamReceipt

from .pairing import canonical, exact, private_ip, valid_printer

VENDOR_SHA256 = "36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0"
LEGACY_ISSUER_SHA256 = "030bca81cece18b7eff3cfd2b75d09d3efca893bc069609e37fa04257fe4d840"
MAX_REPORT = 256 * 1024
SSDP = ("239.255.255.250", 1990)
MAX_DISCOVERY = 64
SIGNATURES = {
    SignatureAlgorithmOID.RSA_WITH_SHA256, SignatureAlgorithmOID.RSA_WITH_SHA384,
    SignatureAlgorithmOID.RSA_WITH_SHA512, SignatureAlgorithmOID.ECDSA_WITH_SHA256,
    SignatureAlgorithmOID.ECDSA_WITH_SHA384, SignatureAlgorithmOID.ECDSA_WITH_SHA512,
}


class PrinterUnavailable(OSError):
    pass


class PrinterIdentityRejected(PrinterUnavailable):
    pass


class ReportAccessDenied(PrinterUnavailable):
    pass


class PrinterRefused(ValueError):
    pass


def discovery_record(data, sender):
    if len(data) > 4096 or not private_ip(sender):
        return None
    try:
        lines = data.decode("utf-8").splitlines()
    except UnicodeError:
        return None
    if not lines or lines[0] not in ("NOTIFY * HTTP/1.1", "HTTP/1.1 200 OK"):
        return None
    fields = {}
    for line in lines[1:]:
        key, colon, value = line.partition(":")
        if colon:
            key = key.lower()
            if key in fields:
                return None
            fields[key] = value.strip()
    if "urn:bambulab-com:device:3dprinter:1" not in (fields.get("nt"), fields.get("st")):
        return None
    printer = {"name": fields.get("devname.bambu.com") or "Bambu Lab printer", "host": sender,
               "serial": fields.get("usn"), "access_code": "discovery-only"}
    if valid_printer(printer):
        del printer["access_code"]
        return printer
    return None


def discover(cancelled):
    found = {}
    with ExitStack() as lifetime:
        listeners = []
        for port in (2021, 1990):
            udp = lifetime.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            udp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                udp.bind(("", port))
            except OSError:
                continue
            udp.setblocking(False)
            listeners.append(udp)
            try:
                udp.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                               socket.inet_aton(SSDP[0]) + socket.inet_aton("0.0.0.0"))
            except OSError:
                # Broadcast-only printers can still be discovered.
                pass
        if not listeners:
            raise OSError("discovery_unavailable")
        request = ("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1990\r\n"
                   'MAN: "ssdp:discover"\r\nMX: 2\r\nST: urn:bambulab-com:device:3dprinter:1\r\n\r\n')
        for udp in listeners[:1]:
            try:
                udp.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 1)
                udp.sendto(request.encode("ascii"), SSDP)
            except OSError:
                pass
        deadline = time.monotonic() + 8
        while not cancelled.is_set() and time.monotonic() < deadline and len(found) < MAX_DISCOVERY:
            readable, _, _ = select.select(listeners, [], [], min(0.25, max(0, deadline - time.monotonic())))
            for ready in readable:
                try:
                    data, (sender, _) = ready.recvfrom(4097)
                except BlockingIOError:
                    continue
                found_item = discovery_record(data, sender)
                if found_item is not None:
                    found[(sender, found_item["serial"])] = found_item
    return sorted(found.values(), key=lambda value: (value["name"].casefold(), value["host"]))


def verify_chain(chain, serial, anchors):
    if not 2 <= len(chain) <= 16 or chain[-1] not in anchors:
        raise PrinterIdentityRejected()
    now = datetime.now(timezone.utc)
    try:
        for index, raw in enumerate(chain):
            cert = x509.load_der_x509_certificate(raw)
            if not cert.not_valid_before_utc <= now <= cert.not_valid_after_utc:
                raise PrinterIdentityRejected()
            key = cert.public_key()
            if not (isinstance(key, rsa.RSAPublicKey) and key.key_size >= 2048
                    or isinstance(key, ec.EllipticCurvePublicKey) and key.key_size >= 256):
                raise PrinterIdentityRejected()
            if cert.signature_algorithm_oid not in SIGNATURES:
                raise PrinterIdentityRejected()
            try:
                constraints = cert.extensions.get_extension_for_class(x509.BasicConstraints).value
            except x509.ExtensionNotFound:
                # OpenSSL has already verified the chain, including the leaf signature.
                # Only the original BBL CA directly issues this extensionless v1 profile.
                legacy = (index == 0 and len(chain) == 2 and cert.version == x509.Version.v1
                          and len(cert.extensions) == 0 and isinstance(key, rsa.RSAPublicKey) and key.key_size == 2048
                          and cert.signature_algorithm_oid == SignatureAlgorithmOID.RSA_WITH_SHA256
                          and hashlib.sha256(chain[1]).hexdigest() == LEGACY_ISSUER_SHA256)
                if not legacy:
                    raise PrinterIdentityRejected() from None
            else:
                if constraints.ca != bool(index):
                    raise PrinterIdentityRejected()
            try:
                eku = cert.extensions.get_extension_for_class(x509.ExtendedKeyUsage).value
            except x509.ExtensionNotFound:
                eku = None
            if eku is not None and ExtendedKeyUsageOID.SERVER_AUTH not in eku:
                raise PrinterIdentityRejected()
            try:
                usage = cert.extensions.get_extension_for_class(x509.KeyUsage).value
            except x509.ExtensionNotFound:
                usage = None
            if usage is not None and (
                (index == 0 and (not usage.digital_signature or usage.key_cert_sign or usage.crl_sign))
                or (index > 0 and not usage.key_cert_sign)
            ):
                raise PrinterIdentityRejected()
            if index > 0:
                continue
            names = [field.value for field in cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)]
            try:
                san = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
            except x509.ExtensionNotFound:
                san = None
            if san is None:
                if names != [serial]:
                    raise PrinterIdentityRejected()
            elif len(san) != 1 or list(san) != [x509.DNSName(serial)] or names not in ([], [serial]):
                raise PrinterIdentityRejected()
    except (ValueError, x509.ExtensionNotFound) as error:
        raise PrinterIdentityRejected() from error


def trust_context(anchor_path):
    pem = anchor_path.read_bytes()
    if hashlib.sha256(pem).hexdigest() != VENDOR_SHA256:
        raise PrinterUnavailable()
    anchors = x509.load_pem_x509_certificates(pem)
    if len(anchors) != 5:
        raise PrinterUnavailable()
    from cryptography.hazmat.primitives.serialization import Encoding
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.check_hostname = False  # Exact serial/CN/SAN validation follows verified chain checking.
    context.verify_mode = ssl.CERT_REQUIRED
    context.load_verify_locations(cadata=pem.decode("ascii"))
    return context, [cert.public_bytes(Encoding.DER) for cert in anchors]


def wire_string(value):
    payload = value.encode("utf-8") if isinstance(value, str) else value
    return len(payload).to_bytes(2, "big") + payload


def packet(header, body):
    length = len(body)
    prefix = bytearray((header,))
    while length > 127:
        prefix.append((length & 127) | 128)
        length >>= 7
    return bytes(prefix) + bytes((length,)) + body


class ReportIdleTimeout(TimeoutError):
    """Safe to ask for status again. No part of an MQTT packet was consumed."""


def read_packet(sock, seconds):
    deadline = time.monotonic() + seconds
    try:
        header = exact(sock, 1, deadline)[0]
    except TimeoutError as error:
        raise ReportIdleTimeout() from error
    length = 0
    for index in range(4):
        digit = exact(sock, 1, deadline)[0]
        length += (digit & 127) << (7 * index)
        if length > MAX_REPORT or (index > 0 and digit == 0):
            break
        if digit < 128:
            return header, exact(sock, length, deadline)
    raise PrinterUnavailable()


@contextmanager
def mqtt_session(printer, anchors_path, *, dial=socket.create_connection, tls=trust_context):
    if not valid_printer(printer):
        raise PrinterRefused()
    context, anchors = tls(anchors_path)
    serial = printer["serial"]
    with dial((printer["host"], 8883), 5) as raw:
        with context.wrap_socket(raw, server_hostname=serial) as client:
            verify_chain(client.get_verified_chain(), serial, anchors)
            client_id = "studio-win-" + uuid.uuid4().hex[:12]
            body = wire_string("MQTT") + b"\x04\xc2\x00\x1e" + wire_string(client_id) + wire_string("bblp")
            client.sendall(packet(0x10, body + wire_string(printer["access_code"])))
            header, response = read_packet(client, 5)
            if header == 0x20 and response in (b"\0\x04", b"\0\x05"):
                raise PrinterRefused()
            if header != 0x20 or response != b"\0\0":
                raise PrinterUnavailable()
            topic = "device/" + serial + "/report"
            client.sendall(packet(0x82, b"\0\x01" + wire_string(topic) + b"\x01"))
            header, response = read_packet(client, 5)
            if header == 0x90 and response == b"\0\x01\x80":
                raise ReportAccessDenied()
            if header != 0x90 or response not in (b"\0\x01\0", b"\0\x01\x01"):
                raise PrinterUnavailable()
            try:
                yield client
            finally:
                try:
                    client.sendall(b"\xe0\0")
                except OSError:
                    pass


def probe(printer, anchors_path):
    with mqtt_session(printer, anchors_path):
        pass


def request_status(client, serial, seq, *, include_version=False):
    topic = wire_string("device/" + serial + "/request")
    query = {"command": "pushall", "push_target": 1, "sequence_id": str(seq), "version": 1}
    client.sendall(packet(0x30, topic + canonical({"pushing": query})))
    if include_version:
        request_version(client, serial, seq + 1)


def request_version(client, serial, seq):
    topic = wire_string("device/" + serial + "/request")
    query = {"command": "get_version", "sequence_id": str(seq)}
    client.sendall(packet(0x30, topic + canonical({"info": query})))


def receive_report(client, serial, *, timeout=20, fresh_only=False):
    header, payload = read_packet(client, timeout)
    if header >> 4 != 3:
        if header == 0xD0 and not payload:
            return None
        raise PrinterUnavailable()
    if len(payload) < 2:
        raise PrinterUnavailable()
    length = int.from_bytes(payload[:2], "big")
    expected = ("device/" + serial + "/report").encode()
    if length != len(expected) or payload[2:2 + length] != expected:
        raise PrinterUnavailable()
    qos = (header >> 1) & 3
    if qos == 1:
        ack = payload[2 + length:4 + length]
        if len(ack) != 2 or ack == bytes(2):
            raise PrinterUnavailable()
        client.sendall(packet(0x40, ack))
        return None if fresh_only and header & 9 else payload[4 + length:]
    if qos == 0:
        return None if fresh_only and header & 9 else payload[2 + length:]
    raise PrinterUnavailable()


def current_print_model_code(service, serial_sha256):
    """Read the model from the same bound report sink used by the write fence."""
    with service.lock:
        sink = getattr(service, "_native_model_sink", None)
        if sink is not None and sink.expected_sha == serial_sha256:
            derived = service.lan_a1_version_printer_type(serial_sha256)
            if derived is not None:
                return derived
            _, evidence = sink.model_status()
            if evidence is not None:
                return evidence.get("printer_type")
    return None


def reports(service, printer, anchors_path, cancelled, update, *, session=mqtt_session):
    serial = printer["serial"]
    digest = hashlib.sha256(serial.encode()).hexdigest()
    failures = 0
    while not cancelled.is_set():
        sink = None
        try:
            with session(printer, anchors_path) as client:
                session_id = str(uuid.uuid4())
                sink = NativeReportSink(service, serial, session_id, digest)
                session_done = threading.Event()

                def close_at_stop():
                    while not session_done.wait(0.2):
                        if cancelled.is_set():
                            try:
                                client.shutdown(socket.SHUT_RDWR)
                            except OSError:
                                pass
                            return

                closer = threading.Thread(target=close_at_stop, daemon=True)
                closer.start()
                try:
                    sequence, query_seq = 0, 1
                    next_query = next_version = time.monotonic()
                    online = False
                    while not cancelled.is_set():
                        now = time.monotonic()
                        if now >= next_query:
                            request_status(client, serial, query_seq, include_version=now >= next_version)
                            if now >= next_version:
                                next_version = now + 20
                            next_query = now + 10
                            query_seq += 2
                        raw = receive_report(client, serial, fresh_only=True)
                        if raw is not None:
                            sequence += 1
                            sink.receive(raw, TaskStreamReceipt(session_id, digest, sequence, time.time(), time.monotonic()))
                            if sink.has_current_full and not online:
                                failures, online = 0, True
                                update(True)
                finally:
                    session_done.set()
                    closer.join(1)
        except (PrinterRefused, ReportAccessDenied):
            return
        except (ValueError, OSError, EOFError):
            pass
        finally:
            if sink is not None:
                sink.disconnect()
            update(False)
        cancelled.wait((1, 3, 10, 30)[min(failures, 3)])
        failures += 1
