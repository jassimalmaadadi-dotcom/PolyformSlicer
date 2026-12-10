"""Authenticated CONNECT gateway for Studio's existing end-to-end TLS streams.

The executable listens ONLY on loopback, behind an explicitly configured TLS
terminator (or with its own TLS). It never decrypts printer/controller traffic,
selects arbitrary destinations, stores jobs, or retries an interrupted stream.
Nothing is installed or exposed by importing this module.
"""
import argparse
import asyncio
import base64
import contextlib
import hashlib
import hmac
import ipaddress
import json
import os
from pathlib import Path
import re
import ssl
import stat
import time
import uuid

MAX_HEADER = 8192
CHUNK = 65536
# Reserved .invalid name: only an attached direct link answers it (DIRECT_LINK_20261102).
DIRECT_TARGET = b'direct.studio.invalid:1'
MAX_DIRECT_OFFER = 2048
PRIVATE_NETWORKS = tuple(ipaddress.ip_network(x) for x in
                         ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '127.0.0.0/8'))


def target(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9.]+:[0-9]{1,5}', value):
        raise ValueError('invalid_target')
    host, port = value.rsplit(':', 1)
    address = ipaddress.IPv4Address(host)
    if str(address) != host or not any(address in network for network in PRIVATE_NETWORKS):
        raise ValueError('invalid_target')
    if not 1 <= int(port) <= 65535 or str(int(port)) != port:
        raise ValueError('invalid_target')
    return host, int(port)


def credentials(username, secret):
    if (not isinstance(username, str) or re.fullmatch(r'[a-z0-9-]{16,64}', username) is None or
            not isinstance(secret, str) or re.fullmatch(r'[0-9a-f]{64}', secret) is None):
        raise ValueError('invalid_credentials')
    return b'Basic ' + base64.b64encode((username + ':' + secret).encode('ascii'))


class DirectOffer(bytes):
    """The raw Studio-Direct-Offer value of a signaling request; never a dial destination."""


def direct_tag_key(secret):
    return hashlib.sha256(b'studio-direct-v1|' + secret.encode('ascii')).digest()


def parse_connect(data, authorization, targets, aliases=None, direct=False, mobile_headers=None):
    """Strict HTTP/1 CONNECT only. Never forward proxy authorization upstream."""
    if len(data) > MAX_HEADER or not data.endswith(b'\r\n\r\n'):
        return 400, None
    lines = data[:-4].split(b'\r\n')
    if not lines or len(lines) > 33:
        return 400, None
    fields = lines[0].split(b' ')
    if len(fields) != 3 or fields[0] != b'CONNECT' or fields[2] != b'HTTP/1.1':
        return 405, None
    headers = {}
    for line in lines[1:]:
        if b':' not in line:
            return 400, None
        key, value = line.split(b':', 1)
        if not re.fullmatch(rb'[A-Za-z0-9-]+', key) or any(c < 32 or c == 127 for c in value):
            return 400, None
        key = key.lower()
        if key in headers:
            return 400, None
        headers[key] = value.strip(b' ')
    if not hmac.compare_digest(headers.get(b'proxy-authorization', b''), authorization):
        return 407, None
    if b'transfer-encoding' in headers or b'content-length' in headers:
        return 400, None
    offer = headers.get(b'studio-direct-offer')
    if direct and fields[1] == DIRECT_TARGET:
        if headers.get(b'host') not in (None, fields[1]):
            return 403, None
        if not offer or len(offer) > MAX_DIRECT_OFFER:
            return 400, None
        return 200, DirectOffer(offer)
    # The offer belongs to the signaling target only. Without a direct link
    # that target stays an unknown destination (403) exactly as before.
    if offer is not None and fields[1] != DIRECT_TARGET:
        return 400, None
    try:
        requested = fields[1].decode('ascii')
        address = (aliases or {}).get(requested)
        if address is None:
            address = target(requested)
    except (UnicodeError, ValueError):
        return 403, None
    if headers.get(b'host') not in (None, fields[1]) or address not in targets:
        return 403, None
    if mobile_headers is not None and address[1] == 8883:
        for field in (b'x-polyform-device-class', b'x-polyform-mobile-session'):
            if field in headers:
                mobile_headers[field] = headers[field].decode('ascii', 'replace')
    return 200, address


class TLSRecordActivity:
    """Recognize complete TLS application records without retaining any payload."""
    def __init__(self):
        self.header = bytearray()
        self.remaining = 0
        self.application = False
        self.valid = True

    def feed(self, data):
        offset = 0
        completed = False
        headers = 0
        while self.valid and offset < len(data):
            if self.remaining:
                skip = min(self.remaining, len(data) - offset)
                self.remaining -= skip
                offset += skip
                if self.remaining == 0 and self.application:
                    completed = True
                continue
            count = min(5 - len(self.header), len(data) - offset)
            self.header.extend(data[offset:offset + count])
            offset += count
            if len(self.header) != 5:
                continue
            # A pathological run of tiny records must not monopolize the relay
            # loop. Stop observing this stream while its forwarding continues.
            headers += 1
            if headers > 256:
                self.valid = False
                break
            kind, major, minor = self.header[:3]
            self.remaining = int.from_bytes(self.header[3:], 'big')
            self.application = kind == 23
            self.valid = kind in (20, 21, 22, 23, 24) and major == 3 and minor <= 3 and self.remaining <= 18432
            self.header.clear()
        return completed and self.valid


class MobileTunnelActivity:
    """An authenticated mobile transport observation, independent of printer state."""
    def __init__(self, presence, handle):
        self.presence, self.handle = presence, handle
        self.client, self.printer = TLSRecordActivity(), TLSRecordActivity()
        self.awaiting_reply = False
        self.exchanges = 0
        self.last_update = None

    def sent(self, data):
        if self.client.feed(data):
            self.awaiting_reply = True

    def returned(self, data):
        if not self.printer.feed(data) or not self.client.valid:
            return
        if self.awaiting_reply:
            self.awaiting_reply = False
            self.exchanges = min(2, self.exchanges + 1)
        # A server handshake or an initial encrypted negotiation alone is
        # insufficient. Wait for two client/peer application-record exchanges.
        if self.exchanges >= 2:
            now = self.presence.clock()
            if self.last_update is None or now - self.last_update >= 1:
                self.presence.flowing(self.handle)
                self.last_update = now


class Gateway:
    def __init__(self, username, secret, targets, *, max_connections=16,
                 header_timeout=5, idle_timeout=90, connect_timeout=5, dial=asyncio.open_connection, aliases=None,
                 direct=None):
        self.authorization = credentials(username, secret)
        # Keyed digest only; the pairing secret itself is not kept.
        self.direct_key = direct_tag_key(secret)
        self.direct = direct  # Optional signaler (remote_direct.DirectServer), attached after it starts.
        self.targets = frozenset(target(x) for x in targets)
        # Controller TLS, printer MQTT and the printer's RTSPS camera at most.
        if not 1 <= len(self.targets) <= 3:
            raise ValueError('invalid_targets')
        self.aliases = {}
        if aliases is not None:
            if not isinstance(aliases, dict) or len(aliases) > 1:
                raise ValueError('invalid_aliases')
            for name, destination in aliases.items():
                if (not isinstance(name, str) or len(name) > 260 or
                        not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.local:[1-9][0-9]{0,4}', name)):
                    raise ValueError('invalid_alias')
                address = target(destination)
                if address not in self.targets or int(name.rsplit(':', 1)[1]) != address[1]:
                    raise ValueError('invalid_alias_target')
                self.aliases[name] = address
        # Further printers the paired iPad registered (further_printers.Destinations):
        # their status and camera ports only. Empty unless the connector attaches one.
        self.further = frozenset
        self.max_connections = max_connections
        self.header_timeout = header_timeout
        self.idle_timeout = idle_timeout
        self.connect_timeout = connect_timeout
        self.dial = dial
        self.mobile_connections = None
        self.active = 0
        self.budget = 30.0
        self.updated = time.monotonic()

    async def reply(self, writer, status):
        reasons = {200: 'Connection Established', 400: 'Bad Request', 403: 'Forbidden',
                   405: 'Method Not Allowed', 407: 'Proxy Authentication Required',
                   502: 'Bad Gateway', 503: 'Service Unavailable'}
        value = f'HTTP/1.1 {status} {reasons[status]}\r\n'
        if status == 407:
            value += 'Proxy-Authenticate: Basic realm="Studio", charset="UTF-8"\r\n'
        if status != 200:
            value += 'Content-Length: 0\r\nConnection: close\r\n'
        writer.write((value + '\r\n').encode('ascii'))
        await asyncio.wait_for(writer.drain(), self.header_timeout)

    async def answer_direct(self, writer, offer):
        try:
            answer = await asyncio.wait_for(self.direct.signal(bytes(offer), self.direct_key), self.header_timeout)
        except ValueError:
            await self.reply(writer, 400)
            return
        except Exception:
            await self.reply(writer, 503)  # No candidates, closed link or timeout: the iPad stays on the relay.
            return
        writer.write(b'HTTP/1.1 200 Connection Established\r\nStudio-Direct-Answer: ' + answer +
                     b'\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
        await asyncio.wait_for(writer.drain(), self.header_timeout)

    async def pump(self, reader, writer, progress, observe=None):
        while True:
            data = await reader.read(CHUNK)
            if not data:
                return
            writer.write(data)
            await asyncio.wait_for(writer.drain(), self.idle_timeout)
            progress()
            if observe is not None:
                observe(data)

    async def handle(self, reader, writer):
        upstream = None
        pumps = []
        admitted = False
        presence = self.mobile_connections
        handle = activity = None
        try:
            now = time.monotonic()
            self.budget = min(30.0, self.budget + max(0, now - self.updated) * 2)
            self.updated = now
            if self.active >= self.max_connections or self.budget < 1:
                await self.reply(writer, 503)
                return
            self.budget -= 1
            self.active += 1
            admitted = True
            try:
                data = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), self.header_timeout)
            except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
                await self.reply(writer, 400)
                return
            mobile_headers = {}
            status, destination = parse_connect(data, self.authorization, self.targets | self.further(), self.aliases,
                                                direct=self.direct is not None, mobile_headers=mobile_headers)
            if status != 200:
                await self.reply(writer, status)
                return
            if isinstance(destination, DirectOffer):
                # Signaling only: answer and close; no upstream and no inner TLS.
                await self.answer_direct(writer, destination)
                return
            try:
                upstream_reader, upstream = await asyncio.wait_for(self.dial(*destination), self.connect_timeout)
            except (OSError, asyncio.TimeoutError):
                await self.reply(writer, 502)
                return
            await self.reply(writer, 200)
            # Only TLS is permitted on the inner stream. Its real certificate,
            # identity and credentials remain verified by the existing client.
            first = await asyncio.wait_for(reader.readexactly(5), self.header_timeout)
            if first[0] != 22 or first[1] != 3 or first[2] not in (1, 2, 3) or not 0 < int.from_bytes(first[3:], 'big') <= 18432:
                return
            if presence is not None and destination[1] == 8883:
                negotiated = getattr(reader, 'mobile_device_class', None)
                device = mobile_headers.get(b'x-polyform-device-class')
                session = mobile_headers.get(b'x-polyform-mobile-session')
                if negotiated and not mobile_headers:
                    device, session = negotiated, str(uuid.uuid4())
                if not negotiated or device == negotiated:
                    handle = presence.open_tunnel(device, session)
                if handle is not None:
                    activity = MobileTunnelActivity(presence, handle)
                    activity.sent(first)
            upstream.write(first)
            await asyncio.wait_for(upstream.drain(), self.header_timeout)
            last_progress = time.monotonic()
            def progress():
                nonlocal last_progress
                last_progress = time.monotonic()
            async def idle_watchdog():
                while True:
                    remaining = self.idle_timeout - (time.monotonic() - last_progress)
                    if remaining <= 0: return
                    await asyncio.sleep(remaining)
            pumps = [asyncio.create_task(self.pump(reader, upstream, progress, activity.sent if activity else None)),
                     asyncio.create_task(self.pump(upstream_reader, writer, progress, activity.returned if activity else None)),
                     asyncio.create_task(idle_watchdog())]
            await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError):
            pass  # Fixed behavior; no raw data, credentials or errors logged.
        finally:
            if handle is not None:
                presence.close_tunnel(handle)
            for task in pumps:
                task.cancel()
            if pumps:
                await asyncio.gather(*pumps, return_exceptions=True)
            for stream in (upstream, writer):
                if stream is not None:
                    stream.close()
                    with contextlib.suppress(OSError, asyncio.TimeoutError):
                        await asyncio.wait_for(stream.wait_closed(), 1)
            if admitted:
                self.active -= 1


def load_config(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as source:
        info = os.fstat(source.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or
                stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1 or info.st_size > MAX_HEADER):
            raise ValueError('private_config_required')
        value = json.loads(source.read(MAX_HEADER + 1))
    if not isinstance(value, dict) or type(value.get('schema_version')) is not int or value['schema_version'] not in (1, 2):
        raise ValueError('invalid_config')
    expected = {'schema_version', 'username', 'secret', 'targets'} | ({'aliases'} if value['schema_version'] == 2 else set())
    if set(value) != expected:
        raise ValueError('invalid_config')
    if not isinstance(value['targets'], list) or len(set(value['targets'])) != len(value['targets']):
        raise ValueError('invalid_targets')
    return Gateway(value['username'], value['secret'], value['targets'], aliases=value.get('aliases'))


async def serve(args):
    gateway = load_config(args.config)
    tls = None
    if args.certificate and args.key:
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.minimum_version = ssl.TLSVersion.TLSv1_2
        tls.set_alpn_protocols(['http/1.1'])
        tls.load_cert_chain(args.certificate, args.key)
    elif not args.behind_local_tls_terminator or args.certificate or args.key:
        raise ValueError('tls_terminator_required')
    server = await asyncio.start_server(gateway.handle, '127.0.0.1', args.port,
                                        ssl=tls, limit=MAX_HEADER, backlog=16)
    async with server:
        await server.serve_forever()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--port', type=int, default=9822)
    parser.add_argument('--certificate', type=Path)
    parser.add_argument('--key', type=Path)
    parser.add_argument('--behind-local-tls-terminator', action='store_true')
    args = parser.parse_args()
    if not 1024 <= args.port <= 65535:
        parser.error('invalid port')
    try:
        asyncio.run(serve(args))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError):
        raise SystemExit('remote_gateway_start_failed') from None


if __name__ == '__main__':
    main()
