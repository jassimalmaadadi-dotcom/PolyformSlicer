import asyncio
import base64
import contextlib
import datetime
import errno
import hashlib
import hmac
import io
import ipaddress
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import stat
import struct
import sys
import tempfile
import time
import unittest
from unittest.mock import AsyncMock, patch

from controller.tests.log_assertions import logged_events

from controller.remote_access import (DIRECT_TARGET, DirectOffer, Gateway, MAX_HEADER, credentials,
                                      direct_tag_key, parse_connect)

try:
    from aioquic.asyncio.protocol import QuicConnectionProtocol
    from aioquic.asyncio.server import QuicServer
    from aioquic.buffer import Buffer
    from aioquic.quic.configuration import QuicConfiguration
    from aioquic.quic.connection import QuicConnection
    from aioquic.quic.packet import QuicPacketType, pull_quic_header
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID
    from controller import remote_direct as direct
    from controller import remote_websocket_connector as connector
except ImportError:
    direct = None
requires_quic = unittest.skipUnless(direct is not None, 'aioquic/cryptography not installed')

# Synthetic pairing only.
USER = 'synthetic-client-0001'
SECRET = 'a' * 64
AUTH = credentials(USER, SECRET)
NONCE = '00112233445566778899aabbccddeeff'
COOKIE = struct.pack('!I', 0x2112A442)
REPLY_HEAD = b'HTTP/1.1 200 Connection Established\r\nStudio-Direct-Answer: '
REPLY_TAIL = b'\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'


def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b'=')


def unb64(value):
    return base64.urlsafe_b64decode(value + b'=' * (-len(value) % 4))


def offer(candidates, nonce=NONCE, **changes):
    value = {'v': 1, 'nonce': nonce, 'candidates': candidates}
    value.update(changes)
    return b64(json.dumps(value).encode())


def signaling(offer_value=None, auth=AUTH, target=DIRECT_TARGET, host=None):
    lines = [b'CONNECT ' + target + b' HTTP/1.1', b'Host: ' + (host or target), b'Proxy-Authorization: ' + auth]
    if offer_value is not None:
        lines.append(b'Studio-Direct-Offer: ' + offer_value)
    return b'\r\n'.join(lines) + b'\r\n\r\n'


def stun_success(transaction, ip, port):
    # Independent encoder (RFC 5389 section 15.2) for parser round trips.
    ip = ipaddress.ip_address(ip)
    mask = COOKIE + transaction
    value = struct.pack('!BBH', 0, 1 if ip.version == 4 else 2, port ^ 0x2112) + bytes(
        a ^ b for a, b in zip(ip.packed, mask))
    attributes = struct.pack('!HH', 0x0020, len(value)) + value
    return struct.pack('!HH', 0x0101, len(attributes)) + COOKIE + transaction + attributes


# RFC 5769 sample responses (sections 2.2 and 2.3). The parser ignores
# MESSAGE-INTEGRITY and FINGERPRINT, so their values are placeholders here.
RFC_TRANSACTION = bytes.fromhex('b7e7a701bc34d686fa87dfae')


def rfc_response(mapped):
    attributes = (bytes.fromhex('8022000b') + b'test vector ' + mapped + bytes.fromhex('00080014') + bytes(20) +
                  bytes.fromhex('80280004c07d4c96'))
    return struct.pack('!HH', 0x0101, len(attributes)) + COOKIE + RFC_TRANSACTION + attributes


def free_udp_port():
    with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as probe:
        probe.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        probe.bind(('::', 0, 0, 0))
        return probe.getsockname()[1]


class FakeLink:
    def __init__(self, ip, trusted=True):
        self.ip, self.established, self.trusted = ipaddress.ip_address(ip), True, trusted


class RecordingSocket:
    """Stands in for the server's socket: records pinned sends, or fails them."""

    def __init__(self, error=None):
        self.sent, self.error = [], error

    def sendmsg(self, buffers, ancdata, flags, address):
        if self.error is not None:
            raise self.error
        self.sent.append((b''.join(buffers), list(ancdata), address))
        return sum(map(len, buffers))


def pin6(ip):
    return [(socket.IPPROTO_IPV6, socket.IPV6_PKTINFO, ipaddress.ip_address(ip).packed + bytes(4))]


def pin4(ip):
    return [(socket.IPPROTO_IP, socket.IP_PKTINFO, bytes(4) + ipaddress.ip_address(ip).packed + bytes(4))]


DIAG_LINE = (r'^direct_diag offered\[v4pub=\d+ v4priv=\d+ v6=\d+\] links=\d+'
             r'( (rx|tx|life)\[(none|[a-z0-9_.]+=\d+( [a-z0-9_.]+=\d+)*)\]){3}$')


def diag_counts(line, group):
    section = line.split(f' {group}[', 1)[1].split(']', 1)[0]
    return {} if section == 'none' else {key: int(value) for key, value in
                                         (item.split('=') for item in section.split(' '))}


async def exchange(port, data):
    reader, writer = await asyncio.open_connection('127.0.0.1', port)
    writer.write(data)
    await writer.drain()
    response = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 3)
    with contextlib.suppress(ConnectionResetError):
        response += await asyncio.wait_for(reader.read(), 3)
    writer.close()
    with contextlib.suppress(ConnectionResetError):
        await writer.wait_closed()
    return response


class FakeSignaler:
    def __init__(self, result=b'c3ludGhldGlj', error=None, delay=0):
        self.result, self.error, self.delay, self.calls = result, error, delay, []

    async def signal(self, offer_value, key):
        self.calls.append((offer_value, key))
        await asyncio.sleep(self.delay)
        if self.error is not None:
            raise self.error
        return self.result


class SignalingParserTests(unittest.TestCase):
    def test_direct_target_only_with_a_signaler(self):
        data = signaling(b'eyJ2IjoxfQ')
        self.assertEqual(parse_connect(data, AUTH, {('127.0.0.1', 9443)}), (403, None))
        status, value = parse_connect(data, AUTH, {('127.0.0.1', 9443)}, direct=True)
        self.assertEqual((status, value, type(value)), (200, b'eyJ2IjoxfQ', DirectOffer))

    def test_offer_header_is_refused_on_every_other_target(self):
        data = signaling(b'eyJ2IjoxfQ', target=b'127.0.0.1:9443')
        for flag in (False, True):
            self.assertEqual(parse_connect(data, AUTH, {('127.0.0.1', 9443)}, direct=flag), (400, None))

    def test_authentication_precedes_signaling(self):
        for flag in (False, True):
            self.assertEqual(parse_connect(signaling(b'eyJ2IjoxfQ', b'Basic bad'), AUTH, set(), direct=flag), (407, None))

    def test_tag_key_is_derived_from_the_hex_secret(self):
        self.assertEqual(direct_tag_key(SECRET), hashlib.sha256(b'studio-direct-v1|' + b'a' * 64).digest())
        self.assertEqual(Gateway(USER, SECRET, ['127.0.0.1:9443']).direct_key, direct_tag_key(SECRET))


class GatewaySignalingTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dialled = []

        async def dial(host, port):
            self.dialled.append((host, port))
            raise OSError('synthetic')
        self.gateway = Gateway(USER, SECRET, ['127.0.0.1:9443'], header_timeout=.5, dial=dial)
        self.server = await asyncio.start_server(self.gateway.handle, '127.0.0.1', 0, limit=MAX_HEADER)
        self.port = self.server.sockets[0].getsockname()[1]

    async def asyncTearDown(self):
        self.server.close()
        await asyncio.wait_for(self.server.wait_closed(), 2)

    async def exchange(self, data):
        reader, writer = await asyncio.open_connection('127.0.0.1', self.port)
        writer.write(data)
        await writer.drain()
        # A refusal may close before reading the request; the reply is read
        # before the resulting reset can surface.
        response = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 3)
        with contextlib.suppress(ConnectionResetError):
            response += await asyncio.wait_for(reader.read(), 3)
        writer.close()
        with contextlib.suppress(ConnectionResetError):
            await writer.wait_closed()
        return response

    async def test_without_signaler_the_target_stays_forbidden(self):
        for data in (signaling(b'eyJ2IjoxfQ'), signaling()):
            self.assertEqual(await self.exchange(data), b'HTTP/1.1 403 Forbidden' + REPLY_TAIL)
        self.assertIn(b'407 Proxy Authentication Required', await self.exchange(signaling(b'eyJ2IjoxfQ', b'Basic bad')))
        self.assertEqual(self.dialled, [])

    async def test_signaler_answer_is_exact_and_closes_without_dialling(self):
        self.gateway.direct = signaler = FakeSignaler()
        response = await self.exchange(signaling(b'eyJ2IjoxfQ'))
        self.assertEqual(response, REPLY_HEAD + b'c3ludGhldGlj' + REPLY_TAIL)
        self.assertEqual(signaler.calls, [(b'eyJ2IjoxfQ', direct_tag_key(SECRET))])
        self.assertIs(type(signaler.calls[0][0]), bytes)
        self.assertEqual(self.dialled, [])
        self.assertEqual(self.gateway.active, 0)

    async def test_signaler_never_sees_unauthenticated_or_malformed_requests(self):
        self.gateway.direct = signaler = FakeSignaler()
        for data, status in [(signaling(b'eyJ2IjoxfQ', b'Basic bad'), b'407'), (signaling(), b'400'),
                             (signaling(b'x' * 2049), b'400'), (signaling(b'eyJ2IjoxfQ', host=b'other:1'), b'403'),
                             (signaling(b'eyJ2IjoxfQ', target=b'127.0.0.1:9443'), b'400')]:
            with self.subTest(status=status):
                self.assertTrue((await self.exchange(data)).startswith(b'HTTP/1.1 ' + status))
        self.assertEqual(signaler.calls, [])
        self.assertEqual(self.dialled, [])

    async def test_signaler_failures_map_to_fixed_statuses(self):
        for error, delay, status in [(ValueError('invalid_offer'), 0, b'400'), (LookupError('none'), 0, b'503'),
                                     (RuntimeError('closed'), 0, b'503'), (None, 2, b'503')]:
            with self.subTest(status=status, delay=delay):
                self.gateway.direct = FakeSignaler(error=error, delay=delay)
                response = await self.exchange(signaling(b'eyJ2IjoxfQ'))
                self.assertTrue(response.startswith(b'HTTP/1.1 ' + status))
                self.assertNotIn(b'Studio-Direct-Answer', response)

    async def test_admission_budget_applies_to_signaling(self):
        self.gateway.direct = signaler = FakeSignaler()
        self.gateway.budget = 0
        self.assertIn(b'503 Service Unavailable', await self.exchange(signaling(b'eyJ2IjoxfQ')))
        self.assertEqual(signaler.calls, [])


@requires_quic
class OfferAndTagTests(unittest.TestCase):
    def test_spec_tag_vector(self):
        key = hashlib.sha256(b'studio-direct-v1|' + b'a' * 64).digest()
        tag = direct.answer_tag(key, 'eyJ2IjoxfQ', NONCE, ['192.0.2.1:4000', '[2001:db8::1]:4000'], 'b' * 64, 1793600000)
        self.assertEqual(tag, '07ec1970602bfa814f5881683da4a9ad054a6cf511bb2790e94a672daa0aa9f8')

    def test_answer_has_exact_keys_and_verifiable_tag(self):
        key = direct_tag_key(SECRET)
        value = direct.build_answer(key, 'eyJ2IjoxfQ', NONCE, ['[2001:db8::57]:47123', '192.168.100.57:47123'],
                                    'c' * 64, 1793600000)
        self.assertRegex(value, rb'^[A-Za-z0-9_-]+$')
        answer = json.loads(unb64(value))
        self.assertEqual(list(answer), ['v', 'nonce', 'candidates', 'certificate_sha256', 'expires', 'tag'])
        message = ('studio-direct-v1\neyJ2IjoxfQ\n' + NONCE + '\n[2001:db8::57]:47123,192.168.100.57:47123\n' +
                   'c' * 64 + '\n1793600000').encode()
        self.assertTrue(hmac.compare_digest(answer['tag'], hmac.new(key, message, hashlib.sha256).hexdigest()))

    def test_valid_offer_keeps_exact_text_and_normalizes_candidates(self):
        value = offer(['203.0.113.5:51000', '[2001:DB8::5]:51000', '10.0.0.7:51000', '[::ffff:10.0.0.7]:51000'])
        text, nonce, endpoints = direct.parse_offer(value)
        self.assertEqual((text, nonce), (value.decode(), NONCE))
        self.assertEqual(endpoints, [(ipaddress.ip_address('203.0.113.5'), 51000),
                                     (ipaddress.ip_address('2001:db8::5'), 51000),
                                     (ipaddress.ip_address('10.0.0.7'), 51000)])
        largest = offer([f'[ffff:ffff:ffff:ffff:ffff:ffff:ffff:fff{i}]:65535' for i in range(8)])
        self.assertLessEqual(len(largest), 2048)
        self.assertEqual(len(direct.parse_offer(largest)[2]), 8)

    def test_offer_shape_is_exact(self):
        good = json.dumps({'v': 1, 'nonce': NONCE, 'candidates': ['192.0.2.1:1']})
        cases = [b'', b64(good.encode()) + b'=', b'eyJ2IjoxfQ+', b'a', b'eyJ2IjoxfR', b'A' * 2049,
                 b64(b'[]'), b64(b'not json'), b64(b'\xff'), b64(good.replace('"v": 1', '"v": 1, "v": 1').encode()),
                 b64(b'{"v":NaN,"nonce":"' + NONCE.encode() + b'","candidates":["192.0.2.1:1"]}'),
                 offer(['192.0.2.1:1'], v=2), offer(['192.0.2.1:1'], v=True), offer(['192.0.2.1:1'], v='1'),
                 offer(['192.0.2.1:1'], v=1.0), offer(['192.0.2.1:1'], nonce=NONCE.upper()),
                 offer(['192.0.2.1:1'], nonce=NONCE[:-1]), offer(['192.0.2.1:1'], nonce=1), offer([]),
                 offer([f'192.0.2.{i}:1' for i in range(9)]), offer('192.0.2.1:1'), offer([1]),
                 offer(['192.0.2.1:1'], extra=1), b64(json.dumps({'v': 1, 'nonce': NONCE}).encode())]
        for value in cases:
            with self.subTest(value=value[:40]):
                with self.assertRaises(ValueError):
                    direct.parse_offer(value)

    def test_candidates_are_numeric_and_canonical(self):
        for candidate in ['192.0.2.1', '192.0.2.1:0', '192.0.2.1:65536', '192.0.2.1:080', '01.2.3.4:80',
                          '192.0.2.256:80', 'host.example:80', '[fe80::1%en0]:80', '2001:db8::1:80',
                          '[2001:db8::1]', ' 192.0.2.1:80', '192.0.2.1:80 ', '[192.0.2.1]:80', '[::g]:80',
                          '192.0.2.1:８０', '[2001:db8::1]:80\n']:
            with self.subTest(candidate=candidate):
                with self.assertRaises(ValueError):
                    direct.parse_candidate(candidate)
        self.assertEqual(direct.parse_candidate('[::1]:1'), (ipaddress.ip_address('::1'), 1))


@requires_quic
class StunTests(unittest.TestCase):
    def test_binding_request_encoding(self):
        transaction = bytes(range(12))
        self.assertEqual(direct.stun_request(transaction), b'\x00\x01\x00\x00\x21\x12\xa4\x42' + transaction)
        with self.assertRaises(ValueError):
            direct.stun_request(b'short')

    def test_rfc5769_xor_mapped_ipv4_and_ipv6(self):
        v4 = rfc_response(bytes.fromhex('002000080001a147e112a643'))
        v6 = rfc_response(bytes.fromhex('002000140002a1470113a9faa5d3f179bc25f4b5bed2b9d9'))
        self.assertEqual(direct.stun_mapped(v4, RFC_TRANSACTION), (ipaddress.ip_address('192.0.2.1'), 32853))
        self.assertEqual(direct.stun_mapped(v6, RFC_TRANSACTION),
                         (ipaddress.ip_address('2001:db8:1234:5678:11:2233:4455:6677'), 32853))

    def test_round_trip_and_rejections(self):
        transaction = os.urandom(12)
        for ip, port in [('203.0.113.7', 40000), ('2001:1a10::57', 47123), ('255.255.255.254', 65535)]:
            self.assertEqual(direct.stun_mapped(stun_success(transaction, ip, port), transaction),
                             (ipaddress.ip_address(ip), port))
        good = stun_success(transaction, '203.0.113.7', 40000)
        bad = [good[:-1], good[:2] + b'\x00\x0d' + good[4:], b'\x01\x11' + good[2:], good[:4] + b'\x21\x12\xa4\x43' + good[8:],
               stun_success(transaction, '203.0.113.7', 0), good[:20], good[:20 + 4] + b'\x00\x03' + good[26:]]
        for data in bad:
            with self.subTest(data=data.hex()):
                self.assertIsNone(direct.stun_mapped(data, transaction))
        self.assertIsNone(direct.stun_mapped(good, os.urandom(12)))


@requires_quic
class IdentityTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.root)

    def test_created_once_owner_only_and_reused(self):
        certificate, key, fingerprint = direct.load_identity(self.root)
        for name in (direct.CERT_NAME, direct.KEY_NAME):
            info = os.lstat(self.root / name)
            self.assertTrue(stat.S_ISREG(info.st_mode))
            self.assertEqual(stat.S_IMODE(info.st_mode), 0o600)
        der = x509.load_pem_x509_certificate((self.root / direct.CERT_NAME).read_bytes()).public_bytes(
            serialization.Encoding.DER)
        self.assertEqual(fingerprint, hashlib.sha256(der).hexdigest())
        self.assertEqual(certificate.subject.get_attributes_for_oid(NameOID.COMMON_NAME)[0].value, 'studio-direct')
        self.assertIsInstance(key.curve, ec.SECP256R1)
        self.assertGreater(certificate.not_valid_after_utc,
                           datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=3650))
        before = [os.lstat(self.root / name) for name in (direct.CERT_NAME, direct.KEY_NAME)]
        self.assertEqual(direct.load_identity(self.root)[2], fingerprint)
        after = [os.lstat(self.root / name) for name in (direct.CERT_NAME, direct.KEY_NAME)]
        self.assertEqual([(s.st_ino, s.st_mtime_ns) for s in before], [(s.st_ino, s.st_mtime_ns) for s in after])
        self.assertEqual(sorted(p.name for p in self.root.iterdir()), sorted([direct.CERT_NAME, direct.KEY_NAME]))

    def test_unsafe_files_or_directory_are_refused_not_replaced(self):
        fingerprint = direct.load_identity(self.root)[2]
        key = self.root / direct.KEY_NAME
        key.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'unsafe_direct_identity'):
            direct.load_identity(self.root)
        key.chmod(0o600)
        certificate = self.root / direct.CERT_NAME
        moved = self.root / 'elsewhere.pem'
        certificate.rename(moved)
        certificate.symlink_to(moved)
        with self.assertRaisesRegex(ValueError, 'unsafe_direct_identity'):
            direct.load_identity(self.root)
        certificate.unlink()
        moved.rename(certificate)
        self.assertEqual(direct.load_identity(self.root)[2], fingerprint)
        self.root.chmod(0o755)
        with self.assertRaisesRegex(ValueError, 'unsafe_private_directory'):
            direct.load_identity(self.root)
        self.root.chmod(0o700)

    def test_mismatched_pair_is_regenerated(self):
        first = direct.load_identity(self.root)[2]
        other = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'studio-direct')])
        now = datetime.datetime.now(datetime.timezone.utc)
        foreign = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(other.public_key())
                   .serial_number(1).not_valid_before(now).not_valid_after(now + datetime.timedelta(days=3650))
                   .sign(other, hashes.SHA256()))
        (self.root / direct.CERT_NAME).write_bytes(foreign.public_bytes(serialization.Encoding.PEM))
        certificate, key, fingerprint = direct.load_identity(self.root)
        self.assertNotEqual(fingerprint, first)
        self.assertEqual(certificate.public_key(), key.public_key())
        self.assertEqual(stat.S_IMODE(os.lstat(self.root / direct.CERT_NAME).st_mode), 0o600)


@requires_quic
class AddressTests(unittest.TestCase):
    # Synthetic global addresses: one /64 on two interfaces, as on a Mac with
    # Ethernet and Wi-Fi on the same LAN, plus a second prefix.
    ENTRIES = [('en0', '2a02:1:2:3::99', 0xc0),          # Current temporary: the system's preferred source.
               ('en0', '2a02:1:2:3::98', 0xd0),          # Deprecated temporary.
               ('en0', '2a02:1:2:3::a', 0x440),          # RFC 7217 secured: the one to advertise.
               ('en0', '2a02:1:2:3::b', 0x40),           # EUI-64 in the same /64.
               ('en0', '2a02:1:2:4::c', 0x440),          # Secured, other prefix.
               ('en1', '2a02:1:2:3::1', 0x440),          # Secured, same /64, other interface.
               ('en1', '2a02:1:2:3::77', 0xc0)]

    def entries(self, keep=lambda name, ip, flags: True):
        return [(name, ipaddress.ip_address(ip), flags) for name, ip, flags in self.ENTRIES if keep(name, ip, flags)]

    def pick(self, route, entries):
        return direct.pick_stable_ipv6(ipaddress.ip_address(route) if route else None, entries)

    def test_the_stable_address_on_the_route_interface_is_picked(self):
        route = '2a02:1:2:3::99'
        entries = self.entries()
        self.assertEqual(self.pick(route, entries), ipaddress.ip_address('2a02:1:2:3::a'))
        self.assertEqual(self.pick(route, list(reversed(entries))), ipaddress.ip_address('2a02:1:2:3::a'))
        # Secured before EUI-64; the same /64 before another prefix; never another interface.
        no_secured = self.entries(lambda name, ip, flags: ip != '2a02:1:2:3::a')
        self.assertEqual(self.pick(route, no_secured), ipaddress.ip_address('2a02:1:2:3::b'))
        other_prefix = self.entries(lambda name, ip, flags: ip not in ('2a02:1:2:3::a', '2a02:1:2:3::b'))
        self.assertEqual(self.pick(route, other_prefix), ipaddress.ip_address('2a02:1:2:4::c'))
        self.assertEqual(self.pick('2a02:1:2:3::77', entries), ipaddress.ip_address('2a02:1:2:3::1'))
        # A stable route source (temporary addresses switched off) still yields the secured one.
        self.assertEqual(self.pick('2a02:1:2:3::b', entries), ipaddress.ip_address('2a02:1:2:3::a'))
        self.assertEqual(self.pick('2a02:1:2:3::b', no_secured), ipaddress.ip_address('2a02:1:2:3::b'))

    def test_temporary_deprecated_or_unready_addresses_are_never_picked(self):
        route = ipaddress.ip_address('2a02:1:2:3::99')
        for flags in (0x80, 0x10, 0xc0, 0xd0, 0x02, 0x04, 0x08, 0x01, 0x200, 0x1000, 0x450, 0x442):
            with self.subTest(flags=hex(flags)):
                entries = [('en0', route, 0xc0), ('en0', ipaddress.ip_address('2a02:1:2:3::a'), flags)]
                self.assertIsNone(direct.pick_stable_ipv6(route, entries))
        # Not global (ULA, documentation), or a route source on no interface: nothing.
        for address in ('fd00::a', '2001:db8::a'):
            entries = [('en0', route, 0xc0), ('en0', ipaddress.ip_address(address), 0x440)]
            self.assertIsNone(direct.pick_stable_ipv6(route, entries))
        self.assertIsNone(self.pick('2a02:1:2:3::5', self.entries()))
        self.assertIsNone(self.pick(None, self.entries()))
        self.assertIsNone(self.pick('2a02:1:2:3::99', []))

    def test_local_addresses_advertise_the_stable_ipv6_and_the_routed_ipv4(self):
        routes = {socket.AF_INET6: ipaddress.ip_address('2a02:1:2:3::99'), socket.AF_INET: ipaddress.ip_address('192.0.2.57')}
        with patch.object(direct, 'route_source', lambda family, probe: routes[family]):
            self.assertEqual(direct.local_addresses(lambda: self.entries()),
                             (ipaddress.ip_address('2a02:1:2:3::a'), ipaddress.ip_address('192.0.2.57')))
            self.assertEqual(direct.local_addresses(lambda: []), (None, ipaddress.ip_address('192.0.2.57')))
            routes[socket.AF_INET6], routes[socket.AF_INET] = ipaddress.ip_address('fd00::99'), None
            self.assertEqual(direct.local_addresses(lambda: self.entries()), (None, None))
            routes[socket.AF_INET] = ipaddress.ip_address('169.254.1.1')
            self.assertEqual(direct.local_addresses(lambda: self.entries()), (None, None))

    def test_assigned_means_this_mac_can_send_from_it(self):
        for address, expected in (('127.0.0.1', True), ('::1', True), ('192.0.2.10', False), ('2001:db8::57', False)):
            with self.subTest(address=address):
                self.assertIs(direct.assigned(ipaddress.ip_address(address)), expected)

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS interface address flags')
    def test_this_macs_advertised_ipv6_is_stable(self):
        entries = direct.interface_ipv6()
        for name, ip, flags in entries:
            self.assertTrue(name and ip.is_global and isinstance(flags, int))
        route = direct.route_source(socket.AF_INET6, ('2001:4860:4860::8888', 53, 0, 0))
        if route is None or not route.is_global:
            self.skipTest('no global IPv6 route on this Mac')
        v6, _ = direct.local_addresses()
        if v6 is None:
            self.skipTest('no stable global IPv6 on the route interface')
        flags = {ip: (name, flags) for name, ip, flags in entries}
        self.assertEqual(flags[v6][1] & direct.IN6_IFF_UNSTABLE, 0)
        self.assertEqual(flags[v6][0], flags[route][0])   # The interface the default route uses.
        self.assertTrue(direct.assigned(v6))
        self.assertEqual(direct.local_addresses()[0], v6)   # Stable across calls.


def tls_target_files(directory):
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'localhost')])
    now = datetime.datetime.now(datetime.timezone.utc)
    certificate = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
                   .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(days=1))
                   .not_valid_after(now + datetime.timedelta(days=1))
                   .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
                   .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False)
                   .add_extension(x509.SubjectAlternativeName([x509.DNSName('localhost')]), critical=False)
                   .sign(key, hashes.SHA256()))
    pem = certificate.public_bytes(serialization.Encoding.PEM)
    (directory / 'target-cert.pem').write_bytes(pem)
    (directory / 'target-key.pem').write_bytes(key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    return directory / 'target-cert.pem', directory / 'target-key.pem', pem


async def tls_round_trip(reader, writer, payload, cadata):
    # The iPad's inner TLS, end to end with the real target through the stream.
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.load_verify_locations(cadata=cadata.decode())
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    tls = context.wrap_bio(incoming, outgoing, server_hostname='localhost')

    async def flush():
        if data := outgoing.read():
            writer.write(data)
            await writer.drain()

    async def fill():
        data = await asyncio.wait_for(reader.read(65536), 5)
        if not data:
            raise ConnectionError('eof')
        incoming.write(data)
    while True:
        try:
            tls.do_handshake()
            break
        except ssl.SSLWantReadError:
            await flush()
            await fill()
    view = memoryview(payload)
    while view:
        view = view[tls.write(view):]
    await flush()
    echoed = bytearray()
    while len(echoed) < len(payload):
        try:
            echoed += tls.read(65536)
        except ssl.SSLWantReadError:
            await fill()
    return bytes(echoed)


@requires_quic
class DirectServerTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.private = self.root / 'private'
        self.private.mkdir(mode=0o700)
        self.notes = []
        patcher = patch.object(direct, 'note', self.notes.append)
        patcher.start()
        self.addCleanup(patcher.stop)
        certfile, keyfile, self.target_pem = tls_target_files(self.root)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(certfile, keyfile)

        async def echo(reader, writer):
            try:
                while data := await reader.read(65536):
                    writer.write(data)
                    await writer.drain()
            except (OSError, ssl.SSLError):
                pass
            finally:
                writer.close()
        self.target = await asyncio.start_server(echo, '127.0.0.1', 0, ssl=context)
        self.target_port = self.target.sockets[0].getsockname()[1]
        self.gateway = Gateway(USER, SECRET, [f'127.0.0.1:{self.target_port}'], header_timeout=3, idle_timeout=10)
        self.tcp = await asyncio.start_server(self.gateway.handle, '127.0.0.1', 0, limit=MAX_HEADER)
        self.gateway_port = self.tcp.sockets[0].getsockname()[1]
        self.direct = await self.start_direct()
        self.gateway.direct = self.direct
        self.clients = []
        self.extra = []
        self.writers = []

    async def start_direct(self, **options):
        options = {'stun_servers': (), 'allow_loopback': True,
                   'addresses': lambda: (None, ipaddress.ip_address('192.0.2.10')), **options}
        server = await direct.DirectServer.start(self.private, self.gateway_port, **options)
        self.assertTrue(server.dual)
        return server

    async def asyncTearDown(self):
        for writer in self.writers:
            with contextlib.suppress(Exception):
                writer.close()
        for protocol, transport in self.clients:
            with contextlib.suppress(Exception):
                protocol.close()
            if protocol._timer is not None:
                protocol._timer.cancel()
            transport.close()
        for server in [self.direct, *self.extra]:
            await server.aclose()
        for server in (self.tcp, self.target):
            server.close()
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(server.wait_closed(), 2)

    async def signal(self, candidates):
        value = offer(candidates)
        reader, writer = await asyncio.open_connection('127.0.0.1', self.gateway_port)
        writer.write(signaling(value))
        await writer.drain()
        response = await asyncio.wait_for(reader.read(), 5)
        writer.close()
        await writer.wait_closed()
        return value, response

    async def client(self, host='127.0.0.1', local_port=0, timeout=3, server=None):
        configuration = QuicConfiguration(is_client=True, alpn_protocols=[direct.ALPN],
                                          verify_mode=ssl.CERT_NONE, server_name='studio-direct')
        connection = QuicConnection(configuration=configuration)
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        sock.bind(('::', local_port, 0, 0))
        transport, protocol = await asyncio.get_running_loop().create_datagram_endpoint(
            lambda: QuicConnectionProtocol(connection), sock=sock)
        self.clients.append((protocol, transport))
        port = (server or self.direct).port
        protocol.connect(('::ffff:' + host if '.' in host else host, port, 0, 0))
        await asyncio.wait_for(protocol.wait_connected(), timeout)
        return protocol

    def pinned(self, protocol, certificate_sha256):
        # The iPad accepts the server only by the tagged SHA-256 of the leaf DER.
        der = protocol._quic.tls._peer_certificate.public_bytes(serialization.Encoding.DER)
        return hmac.compare_digest(hashlib.sha256(der).hexdigest(), certificate_sha256)

    async def test_ipv6_peers_are_allowed_by_their_64_and_ipv4_by_address(self):
        # The iPad may send QUIC from a temporary IPv6 address it did not offer.
        self.direct.allow([ipaddress.ip_address('2001:db8:1:2::5')])
        self.assertTrue(self.direct.permitted(ipaddress.ip_address('2001:db8:1:2:abcd::9')))
        self.assertFalse(self.direct.permitted(ipaddress.ip_address('2001:db8:1:3::5')))
        self.direct.allow([ipaddress.ip_address('198.51.100.7')])
        self.assertTrue(self.direct.permitted(ipaddress.ip_address('198.51.100.7')))
        self.assertFalse(self.direct.permitted(ipaddress.ip_address('198.51.100.8')))

    async def test_end_to_end_tls_echo_through_quic_and_gateway(self):
        local = free_udp_port()
        value, response = await self.signal([f'127.0.0.1:{local}', f'[::1]:{local}'])
        self.assertTrue(response.startswith(REPLY_HEAD) and response.endswith(REPLY_TAIL))
        answer_value = response[len(REPLY_HEAD):-len(REPLY_TAIL)]
        answer = json.loads(unb64(answer_value))
        self.assertEqual(list(answer), ['v', 'nonce', 'candidates', 'certificate_sha256', 'expires', 'tag'])
        self.assertEqual((answer['v'], answer['nonce']), (1, NONCE))
        self.assertEqual(answer['candidates'], [f'192.0.2.10:{self.direct.port}'])
        self.assertLessEqual(abs(answer['expires'] - (time.time() + 120)), 5)
        expected = direct.answer_tag(direct_tag_key(SECRET), value.decode(), NONCE, answer['candidates'],
                                     answer['certificate_sha256'], answer['expires'])
        self.assertTrue(hmac.compare_digest(answer['tag'], expected))
        on_disk = x509.load_pem_x509_certificate((self.private / direct.CERT_NAME).read_bytes())
        self.assertEqual(answer['certificate_sha256'],
                         hashlib.sha256(on_disk.public_bytes(serialization.Encoding.DER)).hexdigest())
        payload = os.urandom(3 << 20)  # Several send windows each way.
        connect = (f'CONNECT 127.0.0.1:{self.target_port} HTTP/1.1\r\nHost: 127.0.0.1:{self.target_port}\r\n'
                   f'Proxy-Authorization: {AUTH.decode()}\r\n\r\n').encode()
        for host, local_port in (('127.0.0.1', local), ('::1', 0)):
            with self.subTest(host=host):
                protocol = await self.client(host, local_port)
                self.assertTrue(self.pinned(protocol, answer['certificate_sha256']))
                self.assertEqual(protocol._quic._remote_max_streams_bidi, direct.MAX_STREAMS)
                self.assertEqual(protocol._quic._remote_max_streams_uni, 0)
                reader, writer = await protocol.create_stream()
                writer.write(connect)
                head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 3)
                self.assertEqual(head, b'HTTP/1.1 200 Connection Established\r\n\r\n')
                self.assertEqual(await asyncio.wait_for(tls_round_trip(reader, writer, payload, self.target_pem), 20),
                                 payload)
                writer.write_eof()
                self.assertEqual(await asyncio.wait_for(reader.read(), 3), b'')
        for _ in range(100):
            if self.gateway.active == 0 and not any(link.tunnels for link in self.direct.links):
                break
            await asyncio.sleep(.02)
        self.assertEqual(self.gateway.active, 0)
        self.assertEqual(sum(link.established for link in self.direct.links), 2)
        self.assertIn('direct_connection family=v4', self.notes)
        self.assertIn('direct_connection family=v6', self.notes)
        # Reason codes and counts only: no addresses, ports, offers or answers.
        for line in self.notes:
            self.assertRegex(line, r'^direct_[a-z_]+( [a-z_]+=[a-z0-9_]+)*$')
            for secret in [str(self.direct.port), str(local), str(self.target_port), '192.0.2.10', value.decode(),
                           answer_value.decode(), answer['certificate_sha256']]:
                self.assertNotIn(secret, line)

    async def test_wrong_alpn_or_unpinned_certificate_is_detectable(self):
        await self.signal(['127.0.0.1:9'])
        configuration = QuicConfiguration(is_client=True, alpn_protocols=['h3'], verify_mode=ssl.CERT_NONE)
        connection = QuicConnection(configuration=configuration)
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        sock.bind(('::', 0, 0, 0))
        transport, protocol = await asyncio.get_running_loop().create_datagram_endpoint(
            lambda: QuicConnectionProtocol(connection), sock=sock)
        self.clients.append((protocol, transport))
        protocol.connect(('::1', self.direct.port, 0, 0))
        with self.assertRaises((ConnectionError, asyncio.TimeoutError)):
            await asyncio.wait_for(protocol.wait_connected(), 2)
        good = await self.client()
        self.assertFalse(self.pinned(good, 'f' * 64))

    async def test_non_allowlisted_datagrams_never_reach_quic(self):
        initial = bytes([0xc0]) + struct.pack('!I', 1) + b'\x08' + os.urandom(8) + b'\x08' + os.urandom(8) + bytes(1200)
        stranger, v6 = ('::ffff:198.51.100.9', 5000, 0, 0), ('2001:db8::9', 5000, 0, 0)
        sent = []
        with patch.object(QuicServer, 'datagram_received') as quic, \
                patch.object(self.direct, 'send', lambda data, ip, port: sent.append((data, ip, port))):
            for address in (stranger, v6, ('::ffff:198.51.100.10', 5000, 0, 0)):
                self.direct.datagram_received(initial, address)
            quic.assert_not_called()
            await self.direct.signal(offer(['198.51.100.9:5000', '[2001:db8::9]:5000']), direct_tag_key(SECRET))
            self.direct.datagram_received(initial, stranger)        # IPv4-mapped source matches the IPv4 offer.
            self.direct.datagram_received(initial, v6)
            self.direct.datagram_received(initial, ('::ffff:198.51.100.10', 5000, 0, 0))
            self.direct.datagram_received(direct.PUNCH, stranger)   # Fixed bit 0.
            self.direct.datagram_received(stun_success(os.urandom(12), '192.0.2.1', 1), stranger)  # Unexpected STUN.
            self.assertEqual([call.args[1] for call in quic.call_args_list], [stranger, v6])
            self.direct.allowed[ipaddress.ip_address('198.51.100.9')] = asyncio.get_running_loop().time() - 1
            self.direct.datagram_received(initial, stranger)        # Allowance expired.
            self.assertEqual(quic.call_count, 2)
            await asyncio.sleep(.25)
            for task in self.direct.punches:
                task.cancel()
            await asyncio.gather(*self.direct.punches, return_exceptions=True)
        self.assertGreaterEqual(len(sent), 4)
        self.assertEqual({(data, str(ip), port) for data, ip, port in sent},
                         {(direct.PUNCH, '198.51.100.9', 5000), (direct.PUNCH, '2001:db8::9', 5000)})

    async def test_unusable_offer_candidates_are_neither_allowlisted_nor_punched(self):
        self.direct.allow_loopback = False
        sent = []
        with patch.object(self.direct, 'send', lambda *args: sent.append(args)):
            await self.direct.signal(offer(['127.0.0.1:5000', '[::1]:5000', '0.0.0.0:5000', '224.0.0.1:5000',
                                            '255.255.255.255:5000', '169.254.1.1:5000', '[fe80::1]:5000']),
                                     direct_tag_key(SECRET))
            await asyncio.sleep(.15)
        self.assertEqual((sent, self.direct.allowed), ([], {}))

    async def test_punch_cadence_and_stop_once_connected(self):
        loop = asyncio.get_running_loop()
        received = []

        class Catcher(asyncio.DatagramProtocol):
            def datagram_received(self, data, addr):
                received.append(data)
        transport, _ = await loop.create_datagram_endpoint(Catcher, local_addr=('127.0.0.1', 0))
        self.addCleanup(transport.close)
        port = transport.get_extra_info('sockname')[1]
        await self.direct.signal(offer([f'127.0.0.1:{port}']), direct_tag_key(SECRET))
        await asyncio.sleep(.55)
        self.assertGreaterEqual(len(received), 4)
        self.assertEqual(set(received), {direct.PUNCH})
        connected = FakeLink('127.0.0.1')
        self.direct.links.add(connected)
        try:
            await asyncio.sleep(.25)
            count = len(received)
            await asyncio.sleep(.4)
            self.assertEqual(len(received), count)
            self.assertEqual([task for task in self.direct.punches if not task.done()], [])
        finally:
            self.direct.links.discard(connected)

    async def test_connection_limits_per_ip_and_total(self):
        await self.signal(['127.0.0.1:9', '[::1]:9'])
        await self.client()
        await self.client()
        with self.assertRaises(asyncio.TimeoutError):
            await self.client(timeout=.7)   # Third from one IP is dropped before QUIC.
        await self.client('::1')
        self.assertEqual(len(self.direct.links), 3)
        loop_ip = ipaddress.ip_address('192.0.2.77')
        self.assertFalse(self.direct.may_open(loop_ip))  # New links need an offer's allowance.
        self.direct.allow([loop_ip])
        self.assertTrue(self.direct.may_open(loop_ip))
        filler = FakeLink('192.0.2.78')
        self.direct.links.add(filler)
        try:
            self.assertFalse(self.direct.may_open(loop_ip))  # Four in total.
        finally:
            self.direct.links.discard(filler)

    async def test_receive_credit_follows_consumption(self):
        # A local side that never reads: the peer must stall at the stream window.
        held = []

        async def never_read(reader, writer):
            held.append(writer)
            await asyncio.sleep(30)
        sink = await asyncio.start_server(never_read, '127.0.0.1', 0)
        self.direct.gateway_port = sink.sockets[0].getsockname()[1]
        try:
            await self.signal(['127.0.0.1:9'])
            protocol = await self.client()
            reader, writer = await protocol.create_stream()
            size = 16 << 20
            writer.write(bytes(size))
            await asyncio.sleep(1.5)
            [link] = self.direct.links
            [tunnel] = link.tunnels.values()
            stream = link._quic._streams[tunnel.stream_id]
            self.assertLessEqual(tunnel.received - tunnel.consumed, direct.STREAM_WINDOW)
            self.assertLessEqual(stream.max_stream_data_local, tunnel.consumed + direct.STREAM_WINDOW)
            self.assertLess(tunnel.received, size // 4)   # About 2 MB arrive (socket buffers + window).
            self.assertFalse(tunnel.failed)
        finally:
            writer.close()
            for held_writer in held:
                held_writer.close()
            sink.close()

    async def test_stun_mapping_order_and_spoofed_reply_rejection(self):
        loop = asyncio.get_running_loop()
        requests = []
        spoof_transport, _ = await loop.create_datagram_endpoint(asyncio.DatagramProtocol, local_addr=('127.0.0.1', 0))
        self.addCleanup(spoof_transport.close)

        class FakeStun(asyncio.DatagramProtocol):
            def connection_made(self, transport):
                self.transport = transport

            def datagram_received(self, data, addr):
                requests.append(data)
                transaction = data[8:20]
                spoof_transport.sendto(stun_success(transaction, '198.51.100.66', 1111), addr)
                self.transport.sendto(stun_success(transaction, '203.0.113.7', 40000), addr)
        stun_transport, _ = await loop.create_datagram_endpoint(FakeStun, local_addr=('127.0.0.1', 0))
        self.addCleanup(stun_transport.close)
        stun_port = stun_transport.get_extra_info('sockname')[1]
        server = await self.start_direct(stun_servers=[('127.0.0.1', stun_port)], addresses=lambda: (
            ipaddress.ip_address('2001:db8::57'), ipaddress.ip_address('192.168.100.57')))
        self.extra.append(server)
        for _ in range(100):
            if 4 in server.mapped:
                break
            await asyncio.sleep(.02)
        self.assertEqual(server.candidates(), [f'[2001:db8::57]:{server.port}', '203.0.113.7:40000',
                                               f'192.168.100.57:{server.port}'])
        self.assertEqual(len(requests[0]), 20)
        self.assertEqual(requests[0][:8], b'\x00\x01\x00\x00' + COOKIE)
        self.assertIn('direct_ready candidates=3', self.notes)
        started = loop.time()
        answer = json.loads(unb64(await server.signal(offer(['127.0.0.1:9']), direct_tag_key(SECRET))))
        self.assertLess(loop.time() - started, .5)   # A fresh mapping needs no wait.
        self.assertEqual(answer['candidates'][1], '203.0.113.7:40000')

    async def test_signal_waits_briefly_for_stun_then_answers_with_host_candidates(self):
        loop = asyncio.get_running_loop()
        silent, _ = await loop.create_datagram_endpoint(asyncio.DatagramProtocol, local_addr=('127.0.0.1', 0))
        self.addCleanup(silent.close)
        server = await self.start_direct(stun_servers=[('127.0.0.1', silent.get_extra_info('sockname')[1])])
        self.extra.append(server)
        started = loop.time()
        answer = json.loads(unb64(await server.signal(offer(['127.0.0.1:9']), direct_tag_key(SECRET))))
        self.assertGreaterEqual(loop.time() - started, 1.3)
        self.assertLess(loop.time() - started, 2.5)
        self.assertEqual(answer['candidates'], [f'192.0.2.10:{server.port}'])

    async def test_no_candidates_is_503_through_the_gateway(self):
        self.direct.addresses = lambda: (None, None)
        _, response = await self.signal(['127.0.0.1:9'])
        self.assertEqual(response, b'HTTP/1.1 503 Service Unavailable' + REPLY_TAIL)
        with self.assertRaises(ValueError):
            await self.direct.signal(b'not-an-offer!', direct_tag_key(SECRET))

    # Hardening after review (link trust, Retry, stream credit, STUN staleness).

    def connect_request(self, auth=AUTH):
        return (f'CONNECT 127.0.0.1:{self.target_port} HTTP/1.1\r\nHost: 127.0.0.1:{self.target_port}\r\n'
                f'Proxy-Authorization: {auth.decode()}\r\n\r\n').encode()

    async def stream(self, protocol, data):
        reader, writer = await protocol.create_stream()
        self.writers.append(writer)
        writer.write(data)   # aioquic assigns the stream ID at the first write.
        return reader, writer

    async def wait_for(self, condition, timeout=5):
        for _ in range(int(timeout / .02)):
            if condition():
                return
            await asyncio.sleep(.02)
        self.fail('condition not reached')

    async def test_untrusted_link_reaches_the_gateway_one_tunnel_at_a_time_until_a_200(self):
        accepted, held = asyncio.Queue(), []

        async def gateway(reader, writer):
            held.append(writer)
            await accepted.put((reader, writer))
            await asyncio.sleep(30)
        sink = await asyncio.start_server(gateway, '127.0.0.1', 0)
        self.direct.gateway_port = sink.sockets[0].getsockname()[1]
        try:
            await self.signal(['127.0.0.1:9'])
            protocol = await self.client()
            streams = [await self.stream(protocol, b'stream %d' % index) for index in range(3)]
            [link] = self.direct.links
            replies = [b'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
                       b'HTTP/1.1 200 Connection Established\r\n\r\n']
            answered = []
            for reply in replies:
                reader, writer = await asyncio.wait_for(accepted.get(), 3)
                await asyncio.sleep(.3)
                self.assertTrue(accepted.empty())   # The others wait for this one's answer.
                self.assertFalse(link.trusted)
                index = int((await asyncio.wait_for(reader.readexactly(8), 3))[-1:])
                writer.write(reply)
                await writer.drain()
                self.assertEqual(await asyncio.wait_for(streams[index][0].readexactly(len(reply)), 3), reply)
                answered.append(index)
            # A 502 proves nothing and frees the slot; the 200 trusts the link and admits the rest at once.
            await asyncio.wait_for(accepted.get(), 3)
            self.assertTrue(link.trusted)
            self.assertIsNone(link.deadline)
            self.assertEqual(len(set(answered)), 2)
            self.assertFalse(any(line.startswith('direct_untrusted') for line in self.notes))
        finally:
            for writer in held:
                writer.close()
            sink.close()

    async def test_refusal_closes_an_untrusted_link_and_drops_its_allowance(self):
        loopback = ipaddress.ip_address('127.0.0.1')
        for request, status in [(self.connect_request(b'Basic bad'), b'407'), (b'GET / HTTP/1.1\r\n\r\n', b'405'),
                                (b'CONNECT 127.0.0.1:1 HTTP/1.1\r\nno colon\r\n\r\n', b'400')]:
            with self.subTest(status=status):
                await self.signal(['127.0.0.1:9'])
                protocol = await self.client()
                link = next(link for link in self.direct.links if not link.ended and not link.trusted)
                reader, _ = await self.stream(protocol, request)
                self.assertTrue((await asyncio.wait_for(reader.readuntil(b'\r\n'), 3)).startswith(b'HTTP/1.1 ' + status))
                await asyncio.wait_for(protocol.wait_closed(), 5)
                self.assertEqual(protocol._quic._close_event.error_code, 0x2)  # CONNECTION_REFUSED
                self.assertNotIn(loopback, self.direct.allowed)
                self.assertFalse(self.direct.permitted(loopback))
                await self.wait_for(lambda: link not in self.direct.links)
        self.assertEqual(self.notes.count('direct_untrusted reason=refused'), 3)
        self.assertEqual(self.gateway.active, 0)

    async def test_a_link_without_a_200_in_time_is_closed_and_a_trusted_one_kept(self):
        with patch.object(direct, 'TRUST_WITHIN', .4):
            await self.signal(['127.0.0.1:9'])
            idle = await self.client()
            await asyncio.wait_for(idle.wait_closed(), 5)
            self.assertIn('direct_untrusted reason=timeout', self.notes)
            self.assertNotIn(ipaddress.ip_address('127.0.0.1'), self.direct.allowed)
            await self.wait_for(lambda: not self.direct.links)
        with patch.object(direct, 'TRUST_WITHIN', 1.5):   # Room for a slow first handshake.
            await self.signal(['127.0.0.1:9'])
            protocol = await self.client()
            reader, writer = await self.stream(protocol, self.connect_request())
            self.assertEqual(await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 3),
                             b'HTTP/1.1 200 Connection Established\r\n\r\n')
            self.assertEqual(await asyncio.wait_for(tls_round_trip(reader, writer, b'ping', self.target_pem), 5),
                             b'ping')
            await asyncio.sleep(2)
        self.assertEqual(self.notes.count('direct_untrusted reason=timeout'), 1)
        [link] = [link for link in self.direct.links if not link.ended]
        self.assertTrue(link.trusted and link.established)
        self.assertFalse(protocol._closed.is_set())

    async def test_after_the_allowance_only_trusted_links_are_honoured(self):
        ip = ipaddress.ip_address('198.51.100.7')
        link = FakeLink('198.51.100.7', trusted=False)
        self.direct.links.add(link)
        try:
            self.assertFalse(self.direct.permitted(ip) or self.direct.may_open(ip))
            self.direct.allow([ip])
            self.assertTrue(self.direct.permitted(ip) and self.direct.may_open(ip))
            self.direct.allowed[ip] = asyncio.get_running_loop().time() - 1
            self.assertFalse(self.direct.permitted(ip))    # Established but never trusted.
            link.trusted = True
            self.assertTrue(self.direct.permitted(ip))     # Its own packets keep flowing...
            self.assertFalse(self.direct.may_open(ip))     # ...but a new link needs a new offer.
            self.assertFalse(self.direct.permitted(ipaddress.ip_address('198.51.100.8')))
        finally:
            self.direct.links.discard(link)

    async def test_initials_get_a_retry_before_any_link_exists(self):
        await self.signal(['127.0.0.1:9'])
        configuration = QuicConfiguration(is_client=True, alpn_protocols=[direct.ALPN], verify_mode=ssl.CERT_NONE)
        connection = QuicConnection(configuration=configuration)
        address = ('::ffff:127.0.0.1', 4444, 0, 0)
        connection.connect(address, now=0)
        initial = connection.datagrams_to_send(now=0)[0][0]
        sent = []
        with patch.object(self.direct._transport, 'sendto', lambda data, to: sent.append((data, to))):
            for _ in range(3):   # Spoofed or not, an Initial without a token creates nothing.
                self.direct.datagram_received(initial, address)
        self.assertEqual(self.direct.links, set())
        self.assertEqual(len(sent), 3)
        for data, to in sent:
            self.assertEqual(to, address)
            self.assertLess(len(data), len(initial))
            self.assertEqual(pull_quic_header(Buffer(data=data), host_cid_length=8).packet_type, QuicPacketType.RETRY)
        protocol = await self.client()
        self.assertEqual(protocol._quic._retry_count, 1)
        self.assertEqual(len(self.direct.links), 1)

    async def test_streams_reset_before_any_data_give_their_credit_back(self):
        await self.signal(['127.0.0.1:9'])
        protocol = await self.client()
        quic, count = protocol._quic, direct.MAX_STREAMS + 4
        for _ in range(count):
            quic.reset_stream(quic.get_next_available_stream_id(), 1)  # RESET_STREAM, no data, no tunnel.
            protocol.transmit()
            await asyncio.sleep(.01)
        # Past MAX_STREAMS this only works if the Mac ended its half of every reset stream.
        reader, writer = await self.stream(protocol, self.connect_request())
        self.assertEqual(await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 5),
                         b'HTTP/1.1 200 Connection Established\r\n\r\n')
        self.assertEqual(await asyncio.wait_for(tls_round_trip(reader, writer, b'ping', self.target_pem), 5), b'ping')
        [link] = self.direct.links
        self.assertEqual((link.next, link.gaps), (count + 1, set()))
        self.assertGreaterEqual(link._quic._local_max_streams_bidi.value, direct.MAX_STREAMS + count)
        self.assertEqual(len(link.tunnels), 1)

    async def test_stream_index_bookkeeping_is_bounded(self):
        await self.signal(['127.0.0.1:9'])
        protocol = await self.client()
        [link] = self.direct.links
        self.assertEqual([link.claim(stream_id) for stream_id in (0, 0, 8, 4, 4, 1, 2, 3, 5)],
                         [True, False, True, True, False, False, False, False, False])
        self.assertEqual((link.next, link.gaps), (3, set()))
        self.assertTrue(link.claim(4 * 10))        # Indexes 3..9 not seen yet.
        self.assertEqual(link.gaps, set(range(3, 10)))
        self.assertTrue(link.claim(4 * 5))
        self.assertEqual(link.gaps, set(range(3, 10)) - {5})
        self.assertFalse(link.claim(4 * (11 + direct.MAX_GAPS)))   # Never within aioquic's limit: close.
        await asyncio.wait_for(protocol.wait_closed(), 5)
        self.assertEqual(protocol._quic._close_event.error_code, 0x4)  # STREAM_LIMIT_ERROR
        self.assertLessEqual(len(link.gaps), direct.MAX_GAPS)

    async def test_stun_mappings_follow_the_host_address_and_the_wall_clock(self):
        now = [1793600000.0]
        host = [(ipaddress.ip_address('2001:db8::57'), ipaddress.ip_address('192.168.100.57'))]
        server = await self.start_direct(addresses=lambda: host[0], clock=lambda: now[0])
        self.extra.append(server)
        server.refresh_host()
        port, v4 = server.port, (ipaddress.ip_address('203.0.113.7'), 40000, now[0])
        server.mapped = {6: (ipaddress.ip_address('2001:db8::99'), 7000, now[0]), 4: v4}
        # An IPv6 STUN answer for another address never replaces the current host address.
        self.assertEqual(server.candidates(), [f'[2001:db8::57]:{port}', '203.0.113.7:40000', f'192.168.100.57:{port}'])
        server.mapped[6] = (ipaddress.ip_address('2001:db8::57'), 7000, now[0])
        self.assertEqual(server.candidates()[0], '[2001:db8::57]:7000')
        for shift in (direct.MAPPING_FRESH + 1, -1):     # Slept past freshness, or the clock went back.
            with self.subTest(shift=shift):
                now[0] = v4[2] + shift
                self.assertEqual(server.candidates(), [f'[2001:db8::57]:{port}', f'192.168.100.57:{port}'])
        now[0] = v4[2]
        server.stun_pending[os.urandom(12)] = (ipaddress.ip_address('192.0.2.1'), 3478, 0)
        server.refresh_host()                            # Same network: kept.
        self.assertEqual(len(server.mapped), 2)
        host[0] = (None, ipaddress.ip_address('192.168.1.57'))
        server.refresh_host()                            # Another network: forgotten.
        self.assertEqual((server.mapped, server.stun_pending), ({}, {}))
        self.assertEqual(server.candidates(), [f'192.168.1.57:{port}'])

    async def test_a_network_change_waits_for_a_new_mapping(self):
        loop = asyncio.get_running_loop()
        public = ['203.0.113.7']

        class FakeStun(asyncio.DatagramProtocol):
            def connection_made(self, transport):
                self.transport = transport

            def datagram_received(self, data, addr):
                self.transport.sendto(stun_success(data[8:20], public[0], 40000), addr)
        stun_transport, _ = await loop.create_datagram_endpoint(FakeStun, local_addr=('127.0.0.1', 0))
        self.addCleanup(stun_transport.close)
        host = [(None, ipaddress.ip_address('192.168.100.57'))]
        server = await self.start_direct(stun_servers=[('127.0.0.1', stun_transport.get_extra_info('sockname')[1])],
                                         addresses=lambda: host[0])
        self.extra.append(server)
        await self.wait_for(lambda: 4 in server.mapped)
        public[0], host[0] = '198.51.100.20', (None, ipaddress.ip_address('10.0.0.57'))
        answer = json.loads(unb64(await server.signal(offer(['127.0.0.1:9']), direct_tag_key(SECRET))))
        self.assertEqual(answer['candidates'], ['198.51.100.20:40000', f'10.0.0.57:{server.port}'])

    # Source pinning (away test, 2 Nov 2026): replies must leave from the address the iPad dialled.

    async def pinned_server(self, host):
        state = {'host': host}
        server = await self.start_direct(addresses=lambda: state['host'])
        self.extra.append(server)
        await asyncio.sleep(.05)   # The first gathering round (no STUN servers) refreshes the host.
        server.refresh_host()
        return server, state

    @staticmethod
    def initial():
        configuration = QuicConfiguration(is_client=True, alpn_protocols=[direct.ALPN], verify_mode=ssl.CERT_NONE)
        connection = QuicConnection(configuration=configuration)
        connection.connect(('::1', 4433, 0, 0), now=0)
        return connection.datagrams_to_send(now=0)[0][0]

    def kind(self, data):
        if data == direct.PUNCH:
            return 'punch'
        return pull_quic_header(Buffer(data=data), host_cid_length=8).packet_type.name.lower()

    async def test_every_send_leaves_from_the_advertised_address_of_its_family(self):
        v6, v4 = ipaddress.ip_address('2a02:1:2:3::a'), ipaddress.ip_address('192.0.2.57')
        peer6, peer4 = ipaddress.ip_address('2001:db8::5'), ipaddress.ip_address('198.51.100.9')
        with patch.object(direct, 'assigned', lambda ip: True):
            server, _ = await self.pinned_server((v6, v4))
            recorder = server.sock = RecordingSocket()
            server.send(direct.PUNCH, peer6, 5000)
            server.send(direct.PUNCH, peer4, 5001)
            # aioquic's own sends (a Retry here) take the same path as punches and STUN.
            server.allow([peer6, peer4])
            for address in (('2001:db8::5', 4444, 0, 0), ('::ffff:198.51.100.9', 4444, 0, 0)):
                server.datagram_received(self.initial(), address)
            self.assertEqual([(self.kind(data), ancdata, address) for data, ancdata, address in recorder.sent],
                             [('punch', pin6(v6), ('2001:db8::5', 5000, 0, 0)),
                              ('punch', pin4(v4), ('::ffff:198.51.100.9', 5001, 0, 0)),
                              ('retry', pin6(v6), ('2001:db8::5', 4444, 0, 0)),
                              ('retry', pin4(v4), ('::ffff:198.51.100.9', 4444, 0, 0))])
            self.assertEqual(server.links, set())

            plain = []
            with patch.object(server.raw, 'sendto', lambda data, address: plain.append(address)):
                # A loopback peer dialled loopback: the system answers from there, pins or not.
                server.sock = RecordingSocket()
                server.send(direct.PUNCH, ipaddress.ip_address('127.0.0.1'), 5002)
                server.send(direct.PUNCH, ipaddress.ip_address('::1'), 5002)
                self.assertEqual((server.sock.sent, plain), ([], [('::ffff:127.0.0.1', 5002, 0, 0), ('::1', 5002, 0, 0)]))
                plain.clear()
                # A full buffer or an unreachable peer drops the datagram, as the network would.
                for error in (BlockingIOError(), OSError(errno.ENOBUFS, 'synthetic'),
                              OSError(errno.EHOSTUNREACH, 'synthetic')):
                    server.sock = RecordingSocket(error)
                    server.send(direct.PUNCH, peer6, 5000)
                    self.assertEqual((plain, set(server.sources)), ([], {4, 6}))
                # The address left this Mac: the system picks the source until the next refresh pins again.
                server.sock = failing = RecordingSocket(OSError(errno.EADDRNOTAVAIL, 'synthetic'))
                server.send(direct.PUNCH, peer6, 5000)
                server.send(direct.PUNCH, peer6, 5000)
                self.assertEqual(plain, [('2001:db8::5', 5000, 0, 0)] * 2)
                self.assertEqual(set(server.sources), {4})
                server.sock = recorder = RecordingSocket()
                server.send(direct.PUNCH, peer4, 5001)
                self.assertEqual(len(recorder.sent), 1)   # IPv4 keeps its own pin.
                server.refresh_host()
                server.send(direct.PUNCH, peer6, 5000)
                self.assertEqual(recorder.sent[-1][1], pin6(v6))
                self.assertEqual(len(plain), 2)
            self.assertEqual(failing.sent, [])

    async def test_a_new_stable_address_is_advertised_and_pinned_on_the_next_signal(self):
        first, second = ipaddress.ip_address('2a02:1:2:3::a'), ipaddress.ip_address('2a02:1:2:3::b')
        v4 = ipaddress.ip_address('192.0.2.57')
        server, state = await self.pinned_server((first, v4))
        recorder, plain = RecordingSocket(), []
        try:
            # Nothing leaves this machine: pinned sends are recorded, unpinned ones captured.
            with patch.object(direct, 'assigned', lambda ip: True), \
                    patch.object(server.raw, 'sendto', lambda data, address: plain.append(address)):
                server.sock = recorder
                for stable in (first, second):
                    state['host'] = (stable, v4)
                    answer = json.loads(unb64(await server.signal(offer(['[2001:db8::5]:5000']),
                                                                  direct_tag_key(SECRET))))
                    self.assertEqual(answer['candidates'],
                                     [f'[{stable}]:{server.port}', f'192.0.2.57:{server.port}'])
                    recorder.sent.clear()
                    await asyncio.sleep(.25)
                    self.assertTrue(recorder.sent)
                    self.assertEqual({(bytes(data), str(ancdata)) for data, ancdata, _ in recorder.sent},
                                     {(direct.PUNCH, str(pin6(stable)))})
                self.assertEqual(plain, [])
                # No IPv6 address to stand behind: no IPv6 candidate and nothing pinned.
                state['host'] = (None, v4)
                answer = json.loads(unb64(await server.signal(offer(['[2001:db8::5]:5000']),
                                                              direct_tag_key(SECRET))))
                self.assertEqual(answer['candidates'], [f'192.0.2.57:{server.port}'])
                self.assertNotIn(6, server.sources)
                await asyncio.sleep(.15)
                self.assertTrue(plain)
        finally:
            for task in server.punches:
                task.cancel()
            await asyncio.gather(*server.punches, return_exceptions=True)

    async def test_pinned_retry_handshake_and_tunnels_with_lifecycle_counts(self):
        # This machine's own advertised addresses (the stable IPv6, the routed
        # IPv4): real pinned sendmsg for Retry, handshake and tunnel data. A
        # datagram to a local address never leaves the machine.
        v6, v4 = direct.local_addresses()
        targets = [(ip, free_udp_port()) for ip in (v4, v6) if ip is not None and direct.assigned(ip)]
        if not targets:
            self.skipTest('no non-loopback address on this machine')
        families = [ip.version for ip, _ in targets]
        server, _ = await self.pinned_server((v6, v4))
        self.assertEqual(set(server.sources), set(families))
        candidates = [f'[{ip}]:{port}' if ip.version == 6 else f'{ip}:{port}' for ip, port in targets]
        await server.signal(offer(candidates), direct_tag_key(SECRET))
        first = server.diag
        for ip, local in targets:
            with self.subTest(family=ip.version):
                protocol = await self.client(str(ip), local, server=server)
                self.assertEqual(protocol._quic._retry_count, 1)
                reader, writer = await self.stream(protocol, self.connect_request())
                self.assertEqual(await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 3),
                                 b'HTTP/1.1 200 Connection Established\r\n\r\n')
                self.assertEqual(await asyncio.wait_for(tls_round_trip(reader, writer, b'ping', self.target_pem), 5),
                                 b'ping')
        self.assertTrue(server.links and all(isinstance(link._transport, direct._PinnedTransport)
                                             for link in server.links))
        # A link whose handshake never completes (no common ALPN) is counted as closed early.
        bad_ip, bad_family = targets[-1][0], families[-1]
        configuration = QuicConfiguration(is_client=True, alpn_protocols=['h3'], verify_mode=ssl.CERT_NONE)
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        sock.bind(('::', 0, 0, 0))
        transport, bad = await asyncio.get_running_loop().create_datagram_endpoint(
            lambda: QuicConnectionProtocol(QuicConnection(configuration=configuration)), sock=sock)
        self.clients.append((bad, transport))
        bad.connect(('::ffff:' + str(bad_ip) if bad_family == 4 else str(bad_ip), server.port, 0, 0))
        await self.wait_for(lambda: first['life'].get(f'{bad_family}.early_close'))
        # A newer offer ends the first window at once: one line per offer, and
        # the first window's own timer later changes nothing.
        await server.signal(offer(candidates[:1]), direct_tag_key(SECRET))
        lines = [line for line in self.notes if line.startswith('direct_diag')]
        self.assertEqual(len(lines), 1)
        second = server.diag
        server.diag_end(first)
        self.assertIs(server.diag, second)
        server.diag_end()
        lines = [line for line in self.notes if line.startswith('direct_diag')]
        self.assertEqual(len(lines), 2)
        line = lines[0]
        self.assertRegex(line, DIAG_LINE)
        rx, tx, life = (diag_counts(line, group) for group in ('rx', 'tx', 'life'))
        expected = {}
        for family in families:
            for kind in ('punch', 'retry', 'initial', 'short'):   # Handshake packets ride behind Initials.
                self.assertGreaterEqual(tx.get(f'{family}.{kind}', 0), 1, (family, kind))
            self.assertNotIn(f'{family}.unpinned', tx)
            self.assertNotIn(f'{family}.dropped', tx)
            for kind in ('initial', 'initial_token'):   # Before the Retry, and after it.
                self.assertGreaterEqual(sum(count for key, count in rx.items()
                                            if key.endswith(f'.{family}.{kind}')), 1, (family, kind))
            expected.update({f'{family}.created': 1, f'{family}.handshake': 1})
        expected[f'{bad_family}.created'] += 1
        expected[f'{bad_family}.early_close'] = 1
        self.assertEqual(life, expected)
        self.assertIn(f'links={len(targets)} ', line)
        for value in [str(server.port)] + [str(port) for _, port in targets] + [str(ip) for ip, _ in targets]:
            self.assertNotIn(value, ' '.join(lines))

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS interface address flags')
    async def test_a_pinned_ipv6_source_overrides_the_systems_choice(self):
        # Needs a stable and a temporary global IPv6 on this Mac: a datagram to
        # a local address normally leaves from that address itself.
        entries = direct.interface_ipv6()
        stable = [ip for _, ip, flags in entries if not flags & direct.IN6_IFF_UNSTABLE and direct.assigned(ip)]
        other = [ip for _, ip, flags in entries if flags & 0x80 and not flags & 0x10 and direct.assigned(ip)]
        if not stable or not other:
            self.skipTest('needs a stable and a temporary global IPv6 on this Mac')
        server, _ = await self.pinned_server((stable[0], None))
        self.assertIn(6, server.sources)
        loop = asyncio.get_running_loop()
        receiver = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        self.addCleanup(receiver.close)
        receiver.bind(('::', 0, 0, 0))
        receiver.setblocking(False)

        async def source_of_one_punch():
            server.send(direct.PUNCH, other[0], receiver.getsockname()[1])
            data, address = await asyncio.wait_for(loop.sock_recvfrom(receiver, 64), 2)
            self.assertEqual(data, direct.PUNCH)
            return ipaddress.ip_address(address[0].split('%', 1)[0])
        self.assertEqual(await source_of_one_punch(), stable[0])
        server.sources.clear()
        if await source_of_one_punch() == stable[0]:
            self.skipTest('the system already picks the stable address here')


@requires_quic
class ConnectorDirectStartTests(unittest.IsolatedAsyncioTestCase):
    async def test_start_failure_logs_one_reason_and_stays_relay_only(self):
        with patch.object(direct.DirectServer, 'start', side_effect=OSError(48, 'synthetic')), \
                contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertIsNone(await connector.start_direct(Path('/nonexistent'), 1))
        self.assertEqual(logged_events(self, log.getvalue()), 'direct_unavailable reason=OSError\n')
        with patch.dict(sys.modules, {'controller.remote_direct': None}), \
                contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertIsNone(await connector.start_direct(Path('/nonexistent'), 1))
        self.assertEqual(logged_events(self, log.getvalue()), 'direct_unavailable reason=ModuleNotFoundError\n')

    async def test_unknown_start_failure_uses_fixed_category_without_secret_text(self):
        class PrivateFailure(Exception): pass
        with patch.object(direct.DirectServer, 'start', side_effect=PrivateFailure('secret 192.0.2.1')), \
                contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertIsNone(await connector.start_direct(Path('/nonexistent'), 1))
        self.assertEqual(logged_events(self, log.getvalue()), 'direct_unavailable reason=other\n')
        self.assertNotIn('secret', log.getvalue())
        self.assertNotIn('192.0.2.1', log.getvalue())

    async def test_start_uses_the_private_directory(self):
        root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, root)

        async def no_stun(self):
            return None
        with patch.object(direct.DirectServer, 'gather_forever', no_stun), \
                contextlib.redirect_stderr(io.StringIO()) as log:
            server = await connector.start_direct(root, 1)
            self.assertIsInstance(server, direct.DirectServer)
            await server.aclose()
        self.assertEqual(sorted(p.name for p in root.iterdir()), sorted([direct.CERT_NAME, direct.KEY_NAME]))
        self.assertEqual(logged_events(self, log.getvalue()), 'direct_started family=dual\n')

    def private_configs(self):
        root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, root)
        private = root / 'private'
        private.mkdir()
        private.chmod(0o700)

        def write(name, value):
            path = private / name
            path.write_text(value)
            path.chmod(0o600)
            return path
        gateway = write('gateway.json', json.dumps({'schema_version': 1, 'username': USER, 'secret': SECRET,
                                                    'targets': ['127.0.0.1:9443']}))
        host = write('host.json', json.dumps({'schema_version': 1, 'username': 'synthetic-host-0001',
                                              'secret': 'b' * 64, 'targets': ['127.0.0.1:443']}))
        write('host.endpoint', 'wss://relay.example/studio/v1/host')
        return private, gateway, host

    async def test_kill_switch_file_or_environment_keeps_the_direct_link_off(self):
        root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, root)
        with patch.object(direct.DirectServer, 'start', new=AsyncMock(return_value='started')) as start, \
                contextlib.redirect_stderr(io.StringIO()) as log:
            with patch.dict(os.environ, {'STUDIO_DIRECT_LINK': '0'}):
                self.assertIsNone(await connector.start_direct(root, 1))
            (root / connector.DIRECT_OFF_FILE).touch()
            with patch.dict(os.environ, {'STUDIO_DIRECT_LINK': '1'}):
                self.assertIsNone(await connector.start_direct(root, 1))
            (root / connector.DIRECT_OFF_FILE).unlink()
            (root / connector.DIRECT_OFF_FILE).symlink_to(root / 'missing')   # Present in any form: off.
            self.assertIsNone(await connector.start_direct(root, 1))
            (root / connector.DIRECT_OFF_FILE).unlink()
            with patch.dict(os.environ, {'STUDIO_DIRECT_LINK': '1'}):
                self.assertEqual(await connector.start_direct(root, 1), 'started')
        start.assert_awaited_once_with(root, 1)
        self.assertEqual(logged_events(self, log.getvalue()), 'direct_disabled\n' * 3)

    async def test_kill_switch_leaves_signaling_forbidden_on_the_relay(self):
        private, gateway_config, host_config = self.private_configs()
        (private / connector.DIRECT_OFF_FILE).touch()
        responses = []

        async def relay(client):
            responses.append(await exchange(client.gateway_port, signaling(b'eyJ2IjoxfQ')))
        with patch.object(connector.WebSocketConnector, 'run', relay), \
                patch.object(direct.DirectServer, 'start', new=AsyncMock()) as start, \
                contextlib.redirect_stderr(io.StringIO()) as log:
            await connector.run(gateway_config, host_config)
        self.assertEqual(responses, [b'HTTP/1.1 403 Forbidden' + REPLY_TAIL])
        start.assert_not_called()
        self.assertEqual(logged_events(self, log.getvalue()), 'direct_disabled\n')

    async def test_direct_tunnels_use_their_own_gateway_and_listener(self):
        private, gateway_config, host_config = self.private_configs()
        made, ports = [], {}
        load_config = connector.load_config

        def recording(path):
            made.append((path, load_config(path)))
            return made[-1][1]

        async def no_stun(server):
            return None

        async def relay(client):
            relay_gateway, direct_gateway = [gateway for path, gateway in made if path == gateway_config]
            server = relay_gateway.direct
            ports.update(relay=client.gateway_port, direct=server.gateway_port)
            try:
                self.assertIsInstance(server, direct.DirectServer)
                self.assertIsNone(direct_gateway.direct)   # Signaling only ever arrives through the relay.
                self.assertEqual((direct_gateway.authorization, direct_gateway.targets, direct_gateway.dial),
                                 (relay_gateway.authorization, relay_gateway.targets, relay_gateway.dial))
                # A direct peer that spends the direct gateway's budget leaves the relay's untouched.
                direct_gateway.budget = 0
                self.assertEqual(await exchange(server.gateway_port, signaling(b'eyJ2IjoxfQ')),
                                 b'HTTP/1.1 503 Service Unavailable' + REPLY_TAIL)
                relay_gateway.direct = FakeSignaler()
                self.assertEqual(await exchange(client.gateway_port, signaling(b'eyJ2IjoxfQ')),
                                 REPLY_HEAD + b'c3ludGhldGlj' + REPLY_TAIL)
                direct_gateway.budget = 30.0
                self.assertIn(b' 407 ', await exchange(server.gateway_port, signaling(b'eyJ2IjoxfQ', b'Basic bad')))
                self.assertEqual(await exchange(server.gateway_port, signaling(b'eyJ2IjoxfQ')),
                                 b'HTTP/1.1 403 Forbidden' + REPLY_TAIL)
                self.assertEqual((relay_gateway.active, direct_gateway.active), (0, 0))
            finally:
                relay_gateway.direct = server   # run() closes it.
        with patch.object(connector, 'load_config', recording), \
                patch.object(direct.DirectServer, 'gather_forever', no_stun), \
                patch.object(connector.WebSocketConnector, 'run', relay), \
                contextlib.redirect_stderr(io.StringIO()):
            await connector.run(gateway_config, host_config)
        self.assertEqual(len(ports), 2)
        self.assertNotEqual(ports['relay'], ports['direct'])


if __name__ == '__main__':
    unittest.main()
