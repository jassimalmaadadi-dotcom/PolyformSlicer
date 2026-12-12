"""Direct QUIC link between the paired iPad and this Mac (DIRECT_LINK_20261102).

The relay stays the meeting point and the fallback. An authenticated CONNECT to
the reserved signaling target carries the iPad's offer; the answer names this
Mac's candidates and QUIC certificate, tagged with a key derived from the
pairing secret. Every QUIC stream is then exactly one relay-equivalent stream to
the local gateway, which keeps all authentication, target and inner-TLS rules.
Nothing here parses or logs stream payloads, offers, answers, addresses or ports.

Every datagram to a peer leaves from the address this Mac advertised for its
family: IPv6 from one stable (never temporary or deprecated) address, IPv4 from
the LAN address whose router mapping STUN learned. A wildcard socket otherwise
lets the system pick the source per packet, and the iPad's carrier firewall
drops replies from an address the iPad never sent to.
"""
import asyncio
import base64
import contextlib
import ctypes
import datetime
import errno
import fcntl
import hashlib
import hmac
import ipaddress
import json
import logging
import os
from pathlib import Path
import re
import socket
import stat
import struct
import sys
import time

from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.asyncio.server import QuicServer
from aioquic.buffer import Buffer
from aioquic.quic import events
from aioquic.quic.configuration import SMALLEST_MAX_DATAGRAM_SIZE, QuicConfiguration
from aioquic.quic.packet import QuicErrorCode, QuicPacketType, pull_quic_header
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from .lifecycle import LifecycleError, read_file
from .remote_access import CHUNK
from .diagnostic_log import report as note

ALPN = 'studio-direct-1'
PUNCH = b'\x00studio-punch'  # Fixed bit 0: every QUIC v1 endpoint discards it.
STUN_SERVERS = (('stun.l.google.com', 19302), ('stun.cloudflare.com', 3478))
STUN_COOKIE = 0x2112A442
COOKIE = struct.pack('!I', STUN_COOKIE)
STUN_INTERVAL = 25      # Also keeps the router's UDP mapping alive.
STUN_RESOLVE = 3
STUN_WAIT = 1.5         # A signal waits at most this long for a public IPv4 mapping.
MAPPING_FRESH = 80      # About three missed STUN rounds.
ALLOW_FOR = 120
ANSWER_LIFETIME = 120
PUNCH_FAST, PUNCH_FAST_FOR, PUNCH_SLOW, PUNCH_FOR = .1, 6, 1, 30
MAX_PUNCHES = 4
MAX_ALLOWED = 64
MAX_OFFER = 2048
MAX_CANDIDATES = 8
MAX_LINKS, MAX_LINKS_PER_IP, MAX_STREAMS = 4, 2, 16
MAX_GAPS = 4 * MAX_STREAMS  # Unseen stream indexes below the highest seen; aioquic's limit keeps it <= 16.
IDLE_TIMEOUT = 30
# A link is trusted once one of its tunnels gets the gateway's 200, which needs
# the pairing credentials. Until then one tunnel at a time reaches the gateway.
TRUST_WITHIN = 10
GRANTED = b'HTTP/1.1 200'
REFUSED = (b'HTTP/1.1 400', b'HTTP/1.1 405', b'HTTP/1.1 407')  # No credentials: never a paired iPad.
STATUS_LINE = len(GRANTED)
SEND_WINDOW = 1 << 20      # Unacknowledged bytes per stream before the local read pauses.
STREAM_WINDOW = 1 << 20    # Receive credit per stream beyond what the tunnel has consumed.
CONNECT_TIMEOUT = 5
STREAM_IDLE = 90
LINGER = 10                # After EOF one way, the other way may still finish on its own.
TUNNEL_ERROR = 0x1
CERT_NAME, KEY_NAME = 'direct-cert.pem', 'direct-key.pem'
VALIDITY = datetime.timedelta(days=20 * 365)
RENEW_BEFORE = datetime.timedelta(days=30)
MAX_PEM = 16384
CANDIDATE = re.compile(r'(?:([0-9.]{7,15})|\[([0-9A-Fa-f:.]{2,45})\]):([1-9][0-9]{0,4})')
# Source pinning on the one dual-stack socket (RFC 3542 in6_pktinfo; in_pktinfo
# ipi_spec_dst). Both work for IPv4-mapped destinations on macOS.
PKTINFO6 = getattr(socket, 'IPV6_PKTINFO', None)
PKTINFO4 = getattr(socket, 'IP_PKTINFO', None)
SOURCE_GONE = (errno.EADDRNOTAVAIL, errno.EINVAL)   # The pinned address left this Mac.
# macOS <netinet6/in6_var.h>: SIOCGIFAFLAG_IN6 = _IOWR('i', 73, struct in6_ifreq),
# sizeof(struct in6_ifreq) = 288; the flags come back as an int after the name.
SIOCGIFAFLAG_IN6, IN6_IFREQ_SIZE, IFNAMSIZ, SOCKADDR_IN6 = 0xC1206949, 288, 16, 28
IN6_IFF_SECURED = 0x0400   # RFC 7217 stable address ("secured" in ifconfig).
# ANYCAST, TENTATIVE, DUPLICATED, DETACHED, DEPRECATED, TEMPORARY, OPTIMISTIC, CLAT46.
IN6_IFF_UNSTABLE = 0x0001 | 0x0002 | 0x0004 | 0x0008 | 0x0010 | 0x0080 | 0x0200 | 0x1000
DIAG_FOR = IDLE_TIMEOUT + 10   # Past the idle timeout: a link stuck in its handshake is counted as closed.



def allow_key(ip):
    """IPv4 by address; IPv6 by its /64. A phone or iPad holds several
    temporary IPv6 addresses in one /64 and the system may send QUIC from one
    it did not offer; the gateway still authenticates every stream."""
    return ipaddress.ip_network((ip, 64), strict=False) if ip.version == 6 else ip


def peer_ip(address):
    try:
        ip = ipaddress.ip_address(address[0])
    except (ValueError, TypeError, IndexError):
        return None
    mapped = ip.ipv4_mapped if ip.version == 6 else None
    return mapped if mapped is not None else ip


def parse_candidate(text):
    match = CANDIDATE.fullmatch(text) if isinstance(text, str) else None
    if match is None or int(match[3]) > 65535:
        raise ValueError('invalid_offer')
    try:
        if match[1]:
            ip = ipaddress.IPv4Address(match[1])
            if str(ip) != match[1]:
                raise ValueError('invalid_offer')
        else:
            ip = ipaddress.IPv6Address(match[2])
            if ip.ipv4_mapped is not None:
                ip = ip.ipv4_mapped
    except ipaddress.AddressValueError:
        raise ValueError('invalid_offer') from None
    return ip, int(match[3])


def parse_offer(value):
    """Return (offer text exactly as sent, nonce, [(ip, port)]); ValueError otherwise."""
    if (not isinstance(value, (bytes, bytearray)) or not 0 < len(value) <= MAX_OFFER or
            re.fullmatch(rb'[A-Za-z0-9_-]+', value) is None or len(value) % 4 == 1):
        raise ValueError('invalid_offer')
    value = bytes(value)
    raw = base64.urlsafe_b64decode(value + b'=' * (-len(value) % 4))
    if base64.urlsafe_b64encode(raw).rstrip(b'=') != value:
        raise ValueError('invalid_offer')  # Non-canonical padding bits.

    def unique(pairs):
        result = {}
        for key, item in pairs:
            if key in result:
                raise ValueError('invalid_offer')
            result[key] = item
        return result

    def constant(_):
        raise ValueError('invalid_offer')
    try:
        offer = json.loads(raw.decode('utf-8'), object_pairs_hook=unique, parse_constant=constant)
    except (UnicodeError, RecursionError):
        raise ValueError('invalid_offer') from None
    if (not isinstance(offer, dict) or set(offer) != {'v', 'nonce', 'candidates'} or
            type(offer['v']) is not int or offer['v'] != 1 or not isinstance(offer['nonce'], str) or
            re.fullmatch(r'[0-9a-f]{32}', offer['nonce']) is None or
            not isinstance(offer['candidates'], list) or not 1 <= len(offer['candidates']) <= MAX_CANDIDATES):
        raise ValueError('invalid_offer')
    endpoints = []
    for candidate in offer['candidates']:
        endpoint = parse_candidate(candidate)
        if endpoint not in endpoints:
            endpoints.append(endpoint)
    return value.decode('ascii'), offer['nonce'], endpoints


def answer_tag(key, offer, nonce, candidates, certificate_sha256, expires):
    message = '\n'.join(['studio-direct-v1', offer, nonce, ','.join(candidates),
                         certificate_sha256, str(expires)]).encode('utf-8')
    return hmac.new(key, message, hashlib.sha256).hexdigest()


def build_answer(key, offer, nonce, candidates, certificate_sha256, expires):
    """Return the Studio-Direct-Answer header value (base64url, no padding)."""
    answer = {'v': 1, 'nonce': nonce, 'candidates': list(candidates), 'certificate_sha256': certificate_sha256,
              'expires': expires, 'tag': answer_tag(key, offer, nonce, candidates, certificate_sha256, expires)}
    raw = json.dumps(answer, separators=(',', ':')).encode('ascii')
    return base64.urlsafe_b64encode(raw).rstrip(b'=')


def stun_request(transaction):
    if len(transaction) != 12:
        raise ValueError('invalid_transaction')
    return struct.pack('!HH', 0x0001, 0) + COOKIE + transaction


def stun_mapped(data, transaction):
    """XOR-MAPPED-ADDRESS (ip, port) of an RFC 5389 Binding success response, else None."""
    if not 20 <= len(data) <= 1500:
        return None
    kind, length = struct.unpack_from('!HH', data)
    if kind != 0x0101 or length != len(data) - 20 or length % 4 or data[4:8] != COOKIE or data[8:20] != transaction:
        return None
    offset = 20
    while offset + 4 <= len(data):
        attribute, size = struct.unpack_from('!HH', data, offset)
        value = data[offset + 4:offset + 4 + size]
        if len(value) != size:
            return None
        if attribute == 0x0020:
            if size < 4:
                return None
            port = struct.unpack_from('!H', value, 2)[0] ^ (STUN_COOKIE >> 16)
            mask = COOKIE + transaction
            if value[1] == 1 and size == 8:
                ip = ipaddress.IPv4Address(bytes(a ^ b for a, b in zip(value[4:], mask)))
            elif value[1] == 2 and size == 20:
                ip = ipaddress.IPv6Address(bytes(a ^ b for a, b in zip(value[4:], mask)))
            else:
                return None
            return (ip, port) if port else None
        offset += 4 + size + (-size % 4)
    return None


def route_source(family, probe):
    """The source address the routing table picks toward `probe`, or None.

    Connecting a UDP socket only selects a route and a source address; it sends nothing.
    """
    try:
        with socket.socket(family, socket.SOCK_DGRAM) as probe_socket:
            probe_socket.connect(probe)
            return ipaddress.ip_address(probe_socket.getsockname()[0].split('%', 1)[0])
    except (OSError, ValueError):
        return None


class _SockAddr(ctypes.Structure):
    _fields_ = [('sa_len', ctypes.c_uint8), ('sa_family', ctypes.c_uint8), ('sa_data', ctypes.c_char * 14)]


class _IfAddrs(ctypes.Structure):
    pass


_IfAddrs._fields_ = [('ifa_next', ctypes.POINTER(_IfAddrs)), ('ifa_name', ctypes.c_char_p),
                     ('ifa_flags', ctypes.c_uint), ('ifa_addr', ctypes.POINTER(_SockAddr)),
                     ('ifa_netmask', ctypes.c_void_p), ('ifa_dstaddr', ctypes.c_void_p),
                     ('ifa_data', ctypes.c_void_p)]
_LIBC = []


def _libc():
    if not _LIBC:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.getifaddrs.argtypes = [ctypes.POINTER(ctypes.POINTER(_IfAddrs))]
        libc.getifaddrs.restype = ctypes.c_int
        libc.freeifaddrs.argtypes = [ctypes.POINTER(_IfAddrs)]
        libc.freeifaddrs.restype = None
        _LIBC.append(libc)
    return _LIBC[0]


def interface_ipv6():
    """[(interface name, global IPv6, IN6_IFF flags)] of this Mac.

    getifaddrs and one SIOCGIFAFLAG_IN6 ioctl per address: system calls only,
    nothing that blocks the loop. Any failure gives [] (then no IPv6 candidate).
    """
    if sys.platform != 'darwin':
        return []
    try:
        libc, head, found = _libc(), ctypes.POINTER(_IfAddrs)(), []
        if libc.getifaddrs(ctypes.byref(head)) != 0:
            return []
        try:
            node = head
            while node:
                entry = node.contents
                address = entry.ifa_addr
                if (entry.ifa_name and address and address.contents.sa_family == socket.AF_INET6 and
                        address.contents.sa_len >= SOCKADDR_IN6):
                    raw = ctypes.string_at(address, SOCKADDR_IN6)
                    ip = ipaddress.IPv6Address(raw[8:24])
                    if ip.is_global:
                        found.append((bytes(entry.ifa_name)[:IFNAMSIZ - 1], ip, raw))
                node = entry.ifa_next
        finally:
            libc.freeifaddrs(head)
        result = []
        with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as query:
            for name, ip, raw in found:
                request = bytearray(IN6_IFREQ_SIZE)
                request[:len(name)] = name
                request[IFNAMSIZ:IFNAMSIZ + SOCKADDR_IN6] = raw
                try:
                    fcntl.ioctl(query.fileno(), SIOCGIFAFLAG_IN6, request)
                except OSError:
                    continue   # Flags unknown: never advertised.
                result.append((name.decode('ascii', 'replace'), ip, struct.unpack_from('=i', request, IFNAMSIZ)[0]))
        return result
    except Exception:
        return []   # ctypes or ioctl trouble: no IPv6 candidate rather than a failed signal.


def pick_stable_ipv6(route, entries):
    """The stable global IPv6 on the interface holding `route` (the system's
    preferred source, usually a temporary address), or None.

    Stable means RFC 7217 "secured", EUI-64 or DHCPv6; never temporary,
    deprecated, tentative, duplicated, detached, optimistic, anycast or CLAT.
    Preference: the same /64 as `route`, then secured, then the lowest address,
    so the choice does not change between calls.
    """
    names = {name for name, ip, _ in entries if ip == route}
    usable = [(name, ip, flags) for name, ip, flags in entries
              if name in names and ip.is_global and not flags & IN6_IFF_UNSTABLE]
    if route is None or not usable:
        return None
    return min(usable, key=lambda item: (allow_key(item[1]) != allow_key(route),
                                         not item[2] & IN6_IFF_SECURED, item[1].packed))[1]


def assigned(ip):
    """True when this Mac holds `ip` now and can send from it (bind only, nothing sent)."""
    try:
        with socket.socket(socket.AF_INET6 if ip.version == 6 else socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.bind((str(ip), 0))
        return True
    except OSError:
        return False


def local_addresses(interfaces=interface_ipv6):
    """(stable global IPv6, LAN IPv4) this Mac advertises and sends from.

    IPv6: the stable address on the interface the IPv6 default route uses
    (a temporary address rotates, and the iPad dials exactly what was offered).
    IPv4: the source the routing table picks, which is the address STUN's
    router mapping belongs to. A family without a usable address is None.
    """
    v6 = route_source(socket.AF_INET6, ('2001:4860:4860::8888', 53, 0, 0))
    v6 = pick_stable_ipv6(v6, interfaces()) if v6 is not None and v6.is_global else None
    v4 = route_source(socket.AF_INET, ('8.8.8.8', 53))
    if v4 is not None and (v4.is_loopback or v4.is_link_local or v4.is_unspecified or v4.is_multicast):
        v4 = None
    return v6, v4


def _write_private(path, data):
    # Same-directory temporary file, owner-only from creation, then an atomic
    # rename that replaces (never follows) whatever name was there.
    temporary = path.with_name(f'.{path.name}.{os.urandom(6).hex()}.tmp')
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, 'wb') as target:
            os.fchmod(target.fileno(), 0o600)
            target.write(data)
            target.flush()
            os.fsync(target.fileno())
        os.replace(temporary, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temporary)
        raise


def load_identity(private):
    """(certificate, key, certificate_sha256) from the private directory, created once.

    Existing files must be owner-only regular files reached without symlinks;
    anything else refuses the direct link rather than replacing the files.
    """
    private = Path(private)
    info = os.lstat(private)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError('unsafe_private_directory')
    now = datetime.datetime.now(datetime.timezone.utc)
    try:
        key_pem = read_file(private / KEY_NAME, private=True, maximum=MAX_PEM)
        cert_pem = read_file(private / CERT_NAME, private=True, maximum=MAX_PEM)
    except FileNotFoundError:
        key_pem = cert_pem = None
    except LifecycleError:
        raise ValueError('unsafe_direct_identity') from None
    if key_pem is not None:
        try:
            key = serialization.load_pem_private_key(key_pem, password=None)
            certificate = x509.load_pem_x509_certificate(cert_pem)
            usable = (isinstance(key, ec.EllipticCurvePrivateKey) and isinstance(key.curve, ec.SECP256R1) and
                      certificate.public_key() == key.public_key() and
                      certificate.not_valid_after_utc - RENEW_BEFORE > now)
        except (ValueError, TypeError):
            usable = False
        if usable:
            return certificate, key, hashlib.sha256(certificate.public_bytes(serialization.Encoding.DER)).hexdigest()
    # Missing, unreadable, mismatched or nearly expired: a fresh identity. The
    # iPad learns the new fingerprint from the next tagged answer.
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'studio-direct')])
    certificate = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                   .public_key(key.public_key()).serial_number(x509.random_serial_number())
                   .not_valid_before(now - datetime.timedelta(days=1)).not_valid_after(now + VALIDITY)
                   .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
                   .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
                   .sign(key, hashes.SHA256()))
    _write_private(private / KEY_NAME, key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                                         serialization.NoEncryption()))
    _write_private(private / CERT_NAME, certificate.public_bytes(serialization.Encoding.PEM))
    return certificate, key, hashlib.sha256(certificate.public_bytes(serialization.Encoding.DER)).hexdigest()


def bind_socket(port=0):
    """One UDP socket for STUN, punching and QUIC, so the router mapping STUN
    learns is the one the iPad's packets arrive on. Dual-stack when possible."""
    with contextlib.suppress(OSError):
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            sock.bind(('::', port, 0, 0))
            sock.setblocking(False)
            return sock, True
        except OSError:
            sock.close()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.bind(('0.0.0.0', port))
        sock.setblocking(False)
    except BaseException:
        sock.close()
        raise
    return sock, False


class _Tunnel:
    """One client bidirectional stream pumped to one new local gateway connection."""

    def __init__(self, link, stream_id):
        self.link, self.stream_id = link, stream_id
        self.reader = asyncio.StreamReader()
        self.received = self.consumed = self.credited = 0
        self.failed = False
        self.task = asyncio.create_task(self.run())

    def feed(self, data, end):
        if self.failed:
            return
        if data:
            self.received += len(data)
            # Flow control already bounds this; a peer past it is not trusted further.
            if self.received - self.consumed > 2 * STREAM_WINDOW:
                self.fail()
                return
            self.reader.feed_data(data)
        if end:
            self.reader.feed_eof()

    def fail(self):
        if not self.failed:
            self.failed = True
            self.task.cancel()

    async def inbound(self, writer):
        while data := await self.reader.read(CHUNK):
            self.consumed += len(data)
            writer.write(data)
            await asyncio.wait_for(writer.drain(), STREAM_IDLE)
            if self.consumed - self.credited >= STREAM_WINDOW // 4:
                self.credited = self.consumed
                self.link.transmit()  # Announces the new receive credit.
        if writer.can_write_eof():
            writer.write_eof()

    async def outbound(self, reader):
        link, status = self.link, b''
        while True:
            while link.unacked(self.stream_id) > SEND_WINDOW:
                if link.ended:
                    raise ConnectionResetError()
                await link.wait_progress()
            data = await reader.read(CHUNK)
            if link.ended:
                raise ConnectionResetError()
            link._quic.send_stream_data(self.stream_id, data, end_stream=not data)
            link.transmit()
            # Until the link is trusted, only the gateway's status line (the
            # first bytes it returns) is looked at; nothing after it.
            if not link.trusted and len(status) < STATUS_LINE:
                status += data[:STATUS_LINE - len(status)]
                if len(status) == STATUS_LINE or not data:
                    link.judge(self, status)
            if not data:
                return

    async def run(self):
        link, writer, clean = self.link, None, False
        try:
            await link.admit(self)
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection('127.0.0.1', link.server.gateway_port), CONNECT_TIMEOUT)
            pumps = [asyncio.create_task(self.inbound(writer)), asyncio.create_task(self.outbound(reader))]
            try:
                done, pending = await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    task.result()
                # EOF was forwarded one way; the other way may finish by itself.
                if pending:
                    done, pending = await asyncio.wait(pending, timeout=LINGER)
                    for task in done:
                        task.result()
                clean = not pending
            finally:
                for task in pumps:
                    task.cancel()
                await asyncio.gather(*pumps, return_exceptions=True)
        except Exception:
            pass  # Fixed behavior; payloads and peers are never logged.
        finally:
            link.tunnels.pop(self.stream_id, None)
            link.release(self)
            self.failed = True
            if writer is not None:
                writer.close()
            if not clean:
                link.reset(self.stream_id)


class _Link(QuicConnectionProtocol):
    """One QUIC connection; every client-initiated bidirectional stream is one tunnel."""

    def __init__(self, quic, server, ip):
        super().__init__(quic)
        self.server, self.ip = server, ip
        self.established = self.ended = self.trusted = False
        self.tunnels = {}
        # Client bidirectional stream indexes: every index below `next` was seen
        # except those in `gaps`, so late frames for a finished tunnel are not
        # mistaken for a new stream.
        self.next, self.gaps = 0, set()
        self.probe = None             # The one tunnel that may reach the gateway before trust.
        self.turn = asyncio.Event()   # Set when that slot frees or the link becomes trusted.
        self.deadline = None
        self.progress = asyncio.Event()
        # aioquic 1.7.2 grants peers 128 streams of each kind. The limits are
        # serialised into the handshake after this point, so lowering them here
        # makes the peer itself stay within 16 bidirectional and no
        # unidirectional streams. Tunnels are still counted below.
        with contextlib.suppress(AttributeError):
            quic._local_max_streams_bidi.value = quic._local_max_streams_bidi.sent = MAX_STREAMS
            quic._local_max_streams_uni.value = quic._local_max_streams_uni.sent = 0
        # aioquic 1.7.2 doubles a stream's receive credit whenever half of it has
        # arrived, whether or not anything was read. Credit here follows what
        # the tunnel actually handed to the gateway, so a peer can never make
        # this process hold more than STREAM_WINDOW unread bytes per stream.
        original = getattr(quic, '_write_stream_limits', None)
        if original is not None:
            def write_stream_limits(builder, space, stream):
                tunnel = self.tunnels.get(stream.stream_id)
                if tunnel is not None and stream.max_stream_data_local:
                    target = tunnel.consumed + STREAM_WINDOW
                    if target - stream.max_stream_data_local >= STREAM_WINDOW // 4:
                        stream.max_stream_data_local = target
                # A zero high-water mark disables the receipt-based doubling only.
                highest, stream.receiver.highest_offset = stream.receiver.highest_offset, 0
                try:
                    original(builder=builder, space=space, stream=stream)
                finally:
                    stream.receiver.highest_offset = highest
            quic._write_stream_limits = write_stream_limits

    def datagram_received(self, data, addr):
        super().datagram_received(data, addr)
        self.progress.set()  # Acknowledgements may have opened a send window.

    def transmit(self):
        # Never into a closed socket; a server shutdown still sends its CONNECTION_CLOSE.
        if not self.ended and self._transport is not None and not self._transport.is_closing():
            super().transmit()

    def unacked(self, stream_id):
        # aioquic keeps written-but-unacknowledged bytes in the sender buffer;
        # pausing the local read there is the backpressure it offers.
        stream = self._quic._streams.get(stream_id)
        return len(stream.sender._buffer) if stream is not None else 0

    async def wait_progress(self):
        self.progress.clear()
        with contextlib.suppress(asyncio.TimeoutError):
            await asyncio.wait_for(self.progress.wait(), .25)

    def reset(self, stream_id):
        # Ends both directions of one stream: RESET_STREAM and STOP_SENDING.
        for end in (self._quic.reset_stream, self._quic.stop_stream):
            with contextlib.suppress(ValueError, RuntimeError, AssertionError, KeyError):
                end(stream_id, TUNNEL_ERROR)
        self.transmit()

    def abort_all(self):
        for tunnel in list(self.tunnels.values()):
            tunnel.fail()

    def halt(self):
        self.ended = True
        self.progress.set()
        self.stop_deadline()
        timer = getattr(self, '_timer', None)
        if timer is not None:
            timer.cancel()
            self._timer = None

    # Trust: only the gateway's answer proves the peer holds the pairing credentials.

    async def admit(self, tunnel):
        while not self.trusted:
            if self.probe is None:
                self.probe = tunnel
                return
            self.turn.clear()
            await self.turn.wait()

    def release(self, tunnel):
        if self.probe is tunnel:
            self.probe = None
            self.turn.set()

    def judge(self, tunnel, status):
        if status == GRANTED:
            self.trusted = True
            self.stop_deadline()
            self.turn.set()
        elif status in REFUSED:
            self.server.distrust(self, 'refused')
        else:
            self.release(tunnel)  # Answered (and closed by the gateway): the next stream may try.

    def untrusted(self):
        self.deadline = None
        if not (self.trusted or self.ended):
            self.server.distrust(self, 'timeout')

    def stop_deadline(self):
        if self.deadline is not None:
            self.deadline.cancel()
            self.deadline = None

    def claim(self, stream_id):
        """True the first time a client bidirectional stream index is seen."""
        index = stream_id >> 2
        if stream_id & 3:
            return False
        if index < self.next:
            if index not in self.gaps:
                return False  # Late frames for a stream that already had its turn.
            self.gaps.discard(index)
            return True
        if len(self.gaps) + index - self.next > MAX_GAPS:
            self.close(error_code=QuicErrorCode.STREAM_LIMIT_ERROR)
            return False
        self.gaps.update(range(self.next, index))
        self.next = index + 1
        return True

    def quic_event_received(self, event):
        # Replaces aioquic's stream plumbing: tunnels own their readers.
        if isinstance(event, events.StreamDataReceived):
            self.stream_data(event)
        elif isinstance(event, (events.StreamReset, events.StopSendingReceived)):
            tunnel = self.tunnels.get(event.stream_id)
            if tunnel is not None:
                tunnel.fail()
            elif self.claim(event.stream_id):
                # Never had a tunnel: end our half as well, so aioquic discards
                # the stream and gives the peer its stream credit back.
                self.reset(event.stream_id)
        elif isinstance(event, events.HandshakeCompleted):
            if event.alpn_protocol != ALPN:
                self.close()
                return
            self.established = True
            self.deadline = self._loop.call_later(TRUST_WITHIN, self.untrusted)
            self.server.link_established(self)
        elif isinstance(event, events.ConnectionTerminated):
            if self.established:
                note(f'direct_closed code={int(event.error_code)}')
            self.ended = True
            self.progress.set()
            self.stop_deadline()
            self.abort_all()
            self.server.link_ended(self)

    def stream_data(self, event):
        stream_id = event.stream_id
        tunnel = self.tunnels.get(stream_id)
        if tunnel is None:
            # Only a new client-initiated bidirectional stream opens a tunnel;
            # late frames for a finished tunnel are ignored.
            if not self.claim(stream_id):
                return
            if self.ended or len(self.tunnels) >= MAX_STREAMS:
                self.reset(stream_id)
                return
            tunnel = self.tunnels[stream_id] = _Tunnel(self, stream_id)
        tunnel.feed(event.data, event.end_stream)


class _PinnedTransport:
    """The datagram transport as aioquic sees it (server and every link).

    Retry, version negotiation and all link packets go through DirectServer.emit,
    so they leave from the advertised address. Everything else (receive,
    is_closing, close) is the real transport.
    """

    def __init__(self, transport, server):
        self.transport, self.server = transport, server

    def sendto(self, data, addr=None):
        self.server.emit(data, addr)

    def __getattr__(self, name):
        return getattr(self.transport, name)


class DirectServer(QuicServer):
    """QUIC server on one UDP socket that only listens to allowlisted peers.

    Datagrams pass to QUIC only from an offer candidate IP (for ALLOW_FOR
    seconds) or an IP with an established connection; expected STUN responses
    go to candidate gathering; everything else is dropped before QUIC parsing.
    Every datagram sent leaves from the advertised address of its family.
    """

    def __init__(self, *, configuration, certificate_sha256, gateway_port, stun_servers=STUN_SERVERS,
                 allow_loopback=False, addresses=local_addresses, clock=time.time, sock=None):
        # Retry proves a peer's source address before any link exists, so
        # spoofed Initials cannot hold link slots.
        super().__init__(configuration=configuration, create_protocol=self._create_link, retry=True)
        self.certificate_sha256 = certificate_sha256
        self.gateway_port = gateway_port
        self.stun_servers = tuple(stun_servers)
        self.allow_loopback = allow_loopback  # Tests only: a real offer never names loopback.
        self.addresses, self.clock = addresses, clock
        self.sock, self.raw = sock, None   # The socket (pinned sends) and the real transport (receive).
        self.sources = {}                  # 4 | 6 -> ancillary data pinning that family's source address
        self.port, self.dual, self.closed = 0, False, False
        self.links = set()
        self.allowed = {}        # ip -> loop time the allowance ends
        self.stun_pending = {}   # transaction -> (server ip, server port, sent at)
        self.mapped = {}         # 4 | 6 -> (ip, port, wall-clock time learned; loop time stops in sleep)
        self.host = (None, None)
        self.mapped_v4 = asyncio.Event()
        self.punches, self.tasks = [], set()
        self.gathering = None
        self.opening_ip = None
        self.reported = None
        self.diag = None

    @classmethod
    async def start(cls, private, gateway_port, *, port=0, **options):
        certificate, key, fingerprint = load_identity(private)
        configuration = QuicConfiguration(is_client=False, alpn_protocols=[ALPN], idle_timeout=IDLE_TIMEOUT,
                                          max_stream_data=STREAM_WINDOW, congestion_control_algorithm='cubic')
        configuration.certificate, configuration.private_key = certificate, key
        sock, dual = bind_socket(port)
        for option in (socket.SO_RCVBUF, socket.SO_SNDBUF):
            with contextlib.suppress(OSError):
                sock.setsockopt(socket.SOL_SOCKET, option, 2 << 20)
        try:
            _, server = await asyncio.get_running_loop().create_datagram_endpoint(
                lambda: cls(configuration=configuration, certificate_sha256=fingerprint,
                            gateway_port=gateway_port, sock=sock, **options), sock=sock)
        except BaseException:
            sock.close()
            raise
        server.dual, server.port = dual, sock.getsockname()[1]
        # aioquic's own debug/warning lines carry connection IDs; keep them out.
        quic_logger = logging.getLogger('quic')
        quic_logger.addHandler(logging.NullHandler())
        quic_logger.propagate = False
        server.spawn(server.gather_forever())
        note('direct_started family=' + ('dual' if dual else 'v4'))
        return server

    # Datagram routing.

    def connection_made(self, transport):
        self.raw = transport
        super().connection_made(_PinnedTransport(transport, self))

    def emit(self, data, addr):
        """Send one datagram, from the advertised address of its family.

        One dual-stack socket keeps the port STUN learned; the source address
        travels with each datagram (IPV6_PKTINFO / IP_PKTINFO), because the
        system would otherwise pick it per packet, for IPv6 often a temporary
        address the iPad never dialled, and the iPad's carrier firewall drops
        that reply.
        """
        transport = self.raw
        if transport is None or transport.is_closing():
            return
        if addr is None:
            transport.sendto(data)
            return
        host = addr[0]
        family = 6 if ':' in host and '.' not in host else 4   # IPv4-mapped is IPv4 on the wire.
        # A loopback peer (tests, local harnesses) dialled a loopback address:
        # the system answers it from there. Offers never name loopback.
        loopback = host == '::1' or host.startswith(('127.', '::ffff:127.'))
        source = None if loopback else self.sources.get(family)
        if source is not None and self.sock is not None:
            try:
                self.sock.sendmsg([data], source, 0, addr)
                self.diag_sent(family, data, pinned=True)
                return
            except (BlockingIOError, InterruptedError):
                self.diag_sent(family, data, dropped=True)   # As a congested network would; QUIC resends.
                return
            except OSError as error:
                if error.errno not in SOURCE_GONE:
                    self.diag_sent(family, data, dropped=True)   # Unreachable: as error_received would.
                    return
                # The address left this Mac: the system picks until the next refresh pins again.
                self.sources.pop(family, None)
        self.diag_sent(family, data, pinned=False)
        transport.sendto(data, addr)

    def pin(self):
        # in6_pktinfo {address, ifindex 0}; in_pktinfo {ifindex 0, spec_dst, addr 0}.
        # Only an address this Mac holds now: with a cached route macOS sends
        # an IPv4 datagram from any spec_dst, even one that is not local.
        host_v6, host_v4 = self.host
        self.sources = {}
        if host_v6 is not None and self.dual and PKTINFO6 is not None and assigned(host_v6):
            self.sources[6] = [(socket.IPPROTO_IPV6, PKTINFO6, host_v6.packed + bytes(4))]
        if host_v4 is not None and PKTINFO4 is not None and assigned(host_v4):
            self.sources[4] = [(socket.IPPROTO_IP, PKTINFO4, bytes(4) + host_v4.packed + bytes(4))]

    def datagram_received(self, data, addr):
        try:
            ip = peer_ip(addr)
            if ip is None or not data or self.closed:
                return
            # STUN never sets the QUIC fixed bit; only an expected transaction
            # from the server it was sent to is accepted.
            if len(data) >= 20 and not data[0] & 0xC0 and data[4:8] == COOKIE:
                self.stun_received(data, ip, addr[1])
                return
            self.diag_seen(data, ip, addr[1])
            if not data[0] & 0x40 or not self.permitted(ip):
                return
            if data[0] & 0x80 and self.opens_link(data) and not self.may_open(ip):
                return
            self.opening_ip = ip
            try:
                super().datagram_received(data, addr)
            finally:
                self.opening_ip = None
        except Exception:
            pass  # Fixed behavior: malformed input never reaches the loop's logger.

    # Temporary away-test diagnostics: one direct_diag line per offer, counts
    # only (no addresses or ports). rx: received by match, family and kind
    # (an Initial with a token means the iPad got the Retry). tx: sent by family
    # and kind, plus how many went without a pinned source or were dropped.
    # life: links created, handshakes completed, links closed before (early)
    # or after their handshake, and links still mid-handshake at the end.
    def diag_begin(self, usable):
        self.diag_end()   # A newer offer ends the previous window now; one line each.
        kinds = {'v4pub': 0, 'v4priv': 0, 'v6': 0}
        for ip, _ in usable:
            kinds['v6' if ip.version == 6 else ('v4priv' if ip.is_private else 'v4pub')] += 1
        diag = self.diag = {'exact': set(usable), 'ips': {ip for ip, _ in usable},
                            'nets': {allow_key(ip) for ip, _ in usable if ip.version == 6},
                            'rx': {}, 'tx': {}, 'life': {}, 'kinds': kinds}
        diag['timer'] = self._loop.call_later(DIAG_FOR, self.diag_end, diag)

    def diag_count(self, group, key):
        diag = self.diag
        if diag is not None:
            diag[group][key] = diag[group].get(key, 0) + 1

    def diag_seen(self, data, ip, port):
        diag = self.diag
        if diag is None:
            return
        if (ip, port) in diag['exact']: match = 'exact'
        elif ip in diag['ips']: match = 'ip_port_differs'
        elif ip.version == 6 and allow_key(ip) in diag['nets']: match = 'same64_other_addr'
        else: match = 'unrelated'
        kind = self.packet_kind(data)
        self.diag_count('rx', f'{match}.{ip.version}.{kind}')

    def diag_sent(self, family, data, pinned=False, dropped=False):
        if self.diag is None:
            return
        if dropped:
            self.diag_count('tx', f'{family}.dropped')
            return
        self.diag_count('tx', f'{family}.{self.packet_kind(data)}')
        if not pinned:
            self.diag_count('tx', f'{family}.unpinned')

    def packet_kind(self, data):
        if data == PUNCH:
            return 'punch'
        if not data[0] & 0x40:
            return 'stun' if data[4:8] == COOKIE else 'other'
        if not data[0] & 0x80:
            return 'short'
        try:
            header = pull_quic_header(Buffer(data=data), host_cid_length=self._configuration.connection_id_length)
        except Exception:
            return 'long'   # Counting never fails a send.
        if header.packet_type == QuicPacketType.INITIAL:
            return 'initial_token' if header.token else 'initial'
        return {QuicPacketType.RETRY: 'retry', QuicPacketType.VERSION_NEGOTIATION: 'vn',
                QuicPacketType.HANDSHAKE: 'handshake'}.get(header.packet_type, 'long')

    def diag_end(self, diag=None):
        current = self.diag
        if current is None or (diag is not None and diag is not current):
            return   # That window already ended (a newer offer replaced it).
        self.diag = None
        current['timer'].cancel()
        for link in self.links:
            if not (link.established or getattr(link, 'ended', False)):
                key = f'{self.family(link)}.pending'
                current['life'][key] = current['life'].get(key, 0) + 1

        def counts(group):
            return ' '.join(f'{k}={v}' for k, v in sorted(current[group].items())) or 'none'
        kinds = ' '.join(f'{k}={v}' for k, v in current['kinds'].items())
        note(f'direct_diag offered[{kinds}] links={len(self.links)} rx[{counts("rx")}] '
             f'tx[{counts("tx")}] life[{counts("life")}]')

    def allowance(self, ip):
        key = allow_key(ip)
        until = self.allowed.get(key)
        if until is not None:
            if until > self._loop.time():
                return True
            del self.allowed[key]
        return False

    def permitted(self, ip):
        # After the offer's allowance only a trusted link keeps its exact address.
        return self.allowance(ip) or any(link.trusted and link.ip == ip for link in self.links)

    def opens_link(self, data):
        # Mirrors QuicServer: a full-size Initial to an unknown CID creates a connection.
        try:
            header = pull_quic_header(Buffer(data=data), host_cid_length=self._configuration.connection_id_length)
        except ValueError:
            return False
        return (header.packet_type == QuicPacketType.INITIAL and len(data) >= SMALLEST_MAX_DATAGRAM_SIZE and
                header.destination_cid not in self._protocols)

    def may_open(self, ip):
        # A new link only within an offer's allowance: the iPad signals before
        # every attempt, so a trusted link never opens the door for others.
        return (self.allowance(ip) and len(self.links) < MAX_LINKS and
                sum(link.ip == ip for link in self.links) < MAX_LINKS_PER_IP)

    def _create_link(self, connection, stream_handler=None):
        link = _Link(connection, self, self.opening_ip)
        self.links.add(link)
        self.diag_count('life', f'{self.family(link)}.created')
        return link

    @staticmethod
    def family(link):
        return 6 if link.ip is not None and link.ip.version == 6 else 4

    def link_established(self, link):
        self.diag_count('life', f'{self.family(link)}.handshake')
        note('direct_connection family=' + ('v6' if self.family(link) == 6 else 'v4'))

    def link_ended(self, link):
        if link in self.links:
            self.links.discard(link)
            self.diag_count('life', f'{self.family(link)}.' + ('closed' if link.established else 'early_close'))

    def distrust(self, link, reason):
        # A refusal or no 200 in time: not the paired iPad. Its address loses
        # the offer's allowance (a real iPad signals again) and the link closes.
        note('direct_untrusted reason=' + reason)
        if link.ip is not None:
            self.allowed.pop(allow_key(link.ip), None)
        link.stop_deadline()
        link.abort_all()
        link.close(error_code=QuicErrorCode.CONNECTION_REFUSED)

    def error_received(self, exc):
        pass  # Unreachable punch targets are expected.

    # Candidates.

    def sockaddr(self, ip, port):
        if self.dual:
            return ('::ffff:' + str(ip) if ip.version == 4 else str(ip), port, 0, 0)
        return (str(ip), port) if ip.version == 4 else None

    def send(self, data, ip, port):
        # Punches and STUN: from the advertised address, like every QUIC packet.
        address = self.sockaddr(ip, port)
        if address is not None:
            self.emit(data, address)

    def stun_received(self, data, ip, port):
        transaction = bytes(data[8:20])
        pending = self.stun_pending.get(transaction)
        if pending is None or pending[:2] != (ip, port):
            return
        mapped = stun_mapped(data, transaction)
        if mapped is None or mapped[0].is_unspecified or mapped[0].is_loopback or mapped[0].is_multicast:
            return
        del self.stun_pending[transaction]
        if mapped[0].version == 6 and (mapped[0].is_link_local or not self.dual):
            return
        self.mapped[mapped[0].version] = (mapped[0], mapped[1], self.clock())
        if mapped[0].version == 4:
            self.mapped_v4.set()
        self.report()

    async def resolve(self, host, port):
        infos = await asyncio.wait_for(self._loop.getaddrinfo(
            host, port, type=socket.SOCK_DGRAM, proto=socket.IPPROTO_UDP), STUN_RESOLVE)
        picked = {}
        for family, _, _, _, sockaddr in infos:
            ip = peer_ip(sockaddr)
            version = {socket.AF_INET: 4, socket.AF_INET6: 6}.get(family)
            if ip is not None and ip.version == version and version not in picked:
                picked[version] = (ip, sockaddr[1])
        return list(picked.values())

    def refresh_host(self):
        host = self.addresses()
        if host != self.host:
            # Another network (or a new stable address): mappings (and replies
            # to requests sent from the old one) describe addresses that may no
            # longer work. The next answer advertises the new address.
            self.mapped.clear()
            self.stun_pending.clear()
            self.host = host
        self.pin()   # Every refresh, so a pin dropped after a failed send comes back.

    def fresh(self):
        # Wall clock, so a Mac that slept does not trust what it learned before.
        now = self.clock()
        return {family: value[:2] for family, value in self.mapped.items() if 0 <= now - value[2] <= MAPPING_FRESH}

    async def gather(self):
        self.refresh_host()
        now = self._loop.time()
        for transaction, pending in list(self.stun_pending.items()):
            if now - pending[2] > STUN_INTERVAL:
                del self.stun_pending[transaction]
        results = await asyncio.gather(*(self.resolve(host, port) for host, port in self.stun_servers),
                                       return_exceptions=True)
        for servers in results:
            if isinstance(servers, BaseException):
                continue
            for ip, port in servers:
                # IPv6 STUN only with a dual-stack socket and a global IPv6 route.
                if (ip.version == 6 and (not self.dual or self.host[0] is None)) or len(self.stun_pending) >= 16:
                    continue
                transaction = os.urandom(12)
                self.stun_pending[transaction] = (ip, port, self._loop.time())
                self.send(stun_request(transaction), ip, port)
        self.report()

    async def gather_once(self):
        try:
            self.gathering = asyncio.current_task()
            await self.gather()
        except Exception:
            pass  # A failed round leaves the last known mappings; the next round retries.
        finally:
            self.gathering = None

    async def gather_forever(self):
        while not self.closed:
            await self.gather_once()
            await asyncio.sleep(STUN_INTERVAL)

    def candidates(self):
        """Global IPv6, public IPv4, LAN IPv4 (spec order), without duplicates."""
        fresh = self.fresh()
        host_v6, host_v4 = self.host
        v6 = (host_v6, self.port) if host_v6 is not None and self.dual else None
        if v6 is not None and fresh.get(6, (None,))[0] == host_v6:
            v6 = fresh[6]  # STUN saw the current address itself; keep the port it saw.
        ordered = [v6, fresh.get(4), (host_v4, self.port) if host_v4 is not None else None]
        result = []
        for item in ordered:
            if item is not None:
                text = f'[{item[0]}]:{item[1]}' if item[0].version == 6 else f'{item[0]}:{item[1]}'
                if text not in result:
                    result.append(text)
        return result

    def report(self):
        count = len(self.candidates())
        if count != self.reported:
            self.reported = count
            note(f'direct_ready candidates={count}')

    # Signaling and punching.

    def usable(self, ip):
        if ip.version == 6 and not self.dual:
            return False
        if ip.is_loopback:
            return self.allow_loopback
        return not (ip.is_unspecified or ip.is_multicast or ip.is_link_local or ip.is_reserved)

    def allow(self, ips):
        now = self._loop.time()
        for ip in ips:
            self.allowed[allow_key(ip)] = now + ALLOW_FOR
        for key in [key for key, until in self.allowed.items() if until <= now]:
            del self.allowed[key]
        while len(self.allowed) > MAX_ALLOWED:
            del self.allowed[min(self.allowed, key=self.allowed.get)]

    def punch(self, endpoints):
        if not endpoints:
            return
        self.punches = [task for task in self.punches if not task.done()]
        self.punches.append(self.spawn(self.punch_for(list(endpoints))))
        while len(self.punches) > MAX_PUNCHES:
            self.punches.pop(0).cancel()

    async def punch_for(self, endpoints):
        started = self._loop.time()
        while (elapsed := self._loop.time() - started) < PUNCH_FOR:
            connected = {link.ip for link in self.links if link.established}
            remaining = [(ip, port) for ip, port in endpoints if ip not in connected]
            if not remaining:
                return
            for ip, port in remaining:
                self.send(PUNCH, ip, port)
            await asyncio.sleep(PUNCH_FAST if elapsed < PUNCH_FAST_FOR else PUNCH_SLOW)

    async def signal(self, offer, key):
        """Validate an authenticated offer, allowlist and punch, return the answer header value.

        ValueError: invalid offer. LookupError: no candidate to offer. RuntimeError: closed.
        """
        if self.closed:
            raise RuntimeError('direct_closed')
        offer_text, nonce, endpoints = parse_offer(offer)
        usable = [(ip, port) for ip, port in endpoints if self.usable(ip)]
        # The current addresses first: punches, Retry and QUIC leave from what this answer advertises.
        self.refresh_host()
        self.diag_begin(usable)
        self.allow(ip for ip, _ in usable)
        self.punch(usable)
        if self.stun_servers and 4 not in self.fresh():
            self.mapped_v4.clear()
            if self.gathering is None:
                self.spawn(self.gather_once())
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.mapped_v4.wait(), STUN_WAIT)
        candidates = self.candidates()
        note(f'direct_offer candidates={len(usable)} answer={len(candidates)}')
        if not candidates:
            raise LookupError('direct_no_candidates')
        return build_answer(key, offer_text, nonce, candidates, self.certificate_sha256,
                            int(self.clock()) + ANSWER_LIFETIME)

    # Lifecycle.

    def spawn(self, coroutine):
        task = asyncio.create_task(coroutine)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)
        return task

    def close(self):
        if self.closed:
            return
        self.diag_end()   # A restart mid-window still reports what it saw.
        self.closed = True
        for task in list(self.tasks):
            task.cancel()
        links = list(self.links)
        for link in links:
            link.abort_all()
        with contextlib.suppress(Exception):
            super().close()
        for link in links:
            link.halt()
        self.links.clear()

    async def aclose(self):
        pending = list(self.tasks) + [tunnel.task for link in self.links for tunnel in link.tunnels.values()]
        self.close()
        await asyncio.gather(*pending, return_exceptions=True)
