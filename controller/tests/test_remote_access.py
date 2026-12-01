import asyncio
import base64
import json
import os
from pathlib import Path
import tempfile
import unittest

from controller.remote_access import Gateway, MAX_HEADER, credentials, load_config, parse_connect, target

USER = 'synthetic-client-0001'
SECRET = 'a' * 64
AUTH = credentials(USER, SECRET)
DEST = ('127.0.0.1', 9443)


def request(destination='127.0.0.1:9443', authorization=AUTH, extra=b''):
    return (b'CONNECT ' + destination.encode() + b' HTTP/1.1\r\nHost: ' + destination.encode() +
            b'\r\nProxy-Authorization: ' + authorization + b'\r\n' + extra + b'\r\n')


class RemoteAccessParserTests(unittest.TestCase):
    def test_only_exact_private_numeric_destination(self):
        self.assertEqual(parse_connect(request(), AUTH, {DEST}), (200, DEST))
        for host in ['example.com:9443', '8.8.8.8:9443', '127.0.0.1:22', '127.0.0.2:9443',
                     '127.0.0.1:09443', '127.1:9443', '2130706433:9443', '[::1]:9443']:
            with self.subTest(host=host): self.assertEqual(parse_connect(request(host), AUTH, {DEST})[0], 403)

    def test_exact_bonjour_alias_maps_only_to_preconfigured_private_target(self):
        gateway = Gateway(USER, SECRET, ['127.0.0.1:9443'], aliases={'test-mac.local:9443':'127.0.0.1:9443'})
        self.assertEqual(parse_connect(request('test-mac.local:9443'), AUTH, gateway.targets, gateway.aliases), (200, DEST))
        for name in ['other-mac.local:9443', 'test-mac.local:22', 'test-mac.local:09443', 'test-mac.local.evil.test:9443']:
            self.assertEqual(parse_connect(request(name), AUTH, gateway.targets, gateway.aliases)[0], 403)
        for aliases in [{'test-mac.local:9443':'127.0.0.2:9443'}, {'evil.test:9443':'127.0.0.1:9443'},
                        {'test-mac.local:22':'127.0.0.1:9443'}]:
            with self.assertRaises(ValueError): Gateway(USER, SECRET, ['127.0.0.1:9443'], aliases=aliases)

    def test_authentication_precedes_target_disclosure(self):
        for auth in [b'', b'Basic bogus', credentials(USER, 'b' * 64)]:
            self.assertEqual(parse_connect(request('example.com:22', auth), AUTH, {DEST}), (407, None))

    def test_no_generic_http_or_body_smuggling(self):
        self.assertEqual(parse_connect(b'GET / HTTP/1.1\r\n\r\n', AUTH, {DEST})[0], 405)
        for header in [b'Content-Length: 0\r\n', b'Transfer-Encoding: chunked\r\n',
                       b'Host: other\r\n', b'Proxy-Authorization: x\r\n', b' Bad: x\r\n', b'X: a\x00b\r\n']:
            with self.subTest(header=header): self.assertEqual(parse_connect(request(extra=header), AUTH, {DEST})[0], 400)

    def test_header_size_is_bounded(self):
        self.assertEqual(parse_connect(request(extra=b'X: ' + b'a' * MAX_HEADER + b'\r\n'), AUTH, {DEST})[0], 400)

    def test_credentials_require_high_entropy_shape(self):
        for user, secret in [('a', SECRET), (USER, 'short'), (USER, 'g' * 64), ('a:b' * 9, SECRET)]:
            with self.assertRaises(ValueError): credentials(user, secret)

    def test_gateway_has_at_most_three_fixed_targets(self):
        # Controller TLS, printer MQTT and printer RTSPS camera; never a fourth.
        for values in [[], ['127.0.0.1:1', '127.0.0.1:2', '127.0.0.1:3', '127.0.0.1:4']]:
            with self.assertRaises(ValueError): Gateway(USER, SECRET, values)
        gateway = Gateway(USER, SECRET, ['127.0.0.1:9443', '192.168.1.22:8883', '192.168.1.22:322'])
        self.assertEqual(gateway.targets, frozenset({DEST, ('192.168.1.22', 8883), ('192.168.1.22', 322)}))

    def test_three_target_gateway_admits_only_listed_destinations(self):
        gateway = Gateway(USER, SECRET, ['127.0.0.1:9443', '192.168.1.22:8883', '192.168.1.22:322'],
                          aliases={'test-mac.local:9443': '127.0.0.1:9443'})
        for destination, expected in [('127.0.0.1:9443', DEST), ('192.168.1.22:8883', ('192.168.1.22', 8883)),
                                      ('192.168.1.22:322', ('192.168.1.22', 322)), ('test-mac.local:9443', DEST)]:
            with self.subTest(destination=destination):
                self.assertEqual(parse_connect(request(destination), AUTH, gateway.targets, gateway.aliases), (200, expected))
        for destination in ['192.168.1.22:22', '192.168.1.22:9443', '127.0.0.1:322', '192.168.1.23:322',
                            '192.168.1.22:0322', 'test-mac.local:322', 'printer.local:322', '8.8.8.8:322']:
            with self.subTest(destination=destination):
                self.assertEqual(parse_connect(request(destination), AUTH, gateway.targets, gateway.aliases)[0], 403)

    def test_three_target_gateway_keeps_alias_rules(self):
        targets = ['127.0.0.1:9443', '192.168.1.22:8883', '192.168.1.22:322']
        self.assertEqual(Gateway(USER, SECRET, targets, aliases={'printer.local:322': '192.168.1.22:322'}).aliases,
                         {'printer.local:322': ('192.168.1.22', 322)})
        for aliases in [{'test-mac.local:9443': '127.0.0.1:9443', 'printer.local:322': '192.168.1.22:322'},
                        {'printer.local:322': '192.168.1.23:322'}, {'printer.local:8883': '192.168.1.22:322'},
                        {'printer.local:554': '192.168.1.22:322'}]:
            with self.subTest(aliases=aliases), self.assertRaises(ValueError):
                Gateway(USER, SECRET, targets, aliases=aliases)

    def test_private_config_and_unknown_fields(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / 'config.json'
            value = dict(schema_version=1, username=USER, secret=SECRET, targets=['127.0.0.1:9443'])
            p.write_text(json.dumps(value)); p.chmod(0o600)
            self.assertEqual(load_config(p).targets, frozenset({DEST}))
            p.chmod(0o644)
            with self.assertRaises(ValueError): load_config(p)
            p.chmod(0o600); value['extra'] = True; p.write_text(json.dumps(value))
            with self.assertRaises(ValueError): load_config(p)

    def test_private_config_loads_controller_mqtt_and_camera_targets(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / 'gateway.json'
            value = dict(schema_version=2, username=USER, secret=SECRET,
                         targets=['127.0.0.1:9443', '192.168.1.22:8883', '192.168.1.22:322'],
                         aliases={'test-mac.local:9443': '127.0.0.1:9443'})
            p.write_text(json.dumps(value)); p.chmod(0o600)
            self.assertIn(('192.168.1.22', 322), load_config(p).targets)
            for targets in [value['targets'] + ['192.168.1.22:554'], value['targets'] + ['192.168.1.22:322']]:
                with self.subTest(targets=targets):
                    p.write_text(json.dumps({**value, 'targets': targets}))
                    with self.assertRaises(ValueError): load_config(p)


class RemoteAccessWireTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.received = []
        self.connections = 0
        self.writers = []
        async def echo(reader, writer):
            self.connections += 1; self.writers.append(writer)
            try:
                while data := await reader.read(65536):
                    self.received.append(data); writer.write(data); await writer.drain()
            finally: writer.close()
        self.upstream = await asyncio.start_server(echo, '127.0.0.1', 0)
        self.port = self.upstream.sockets[0].getsockname()[1]
        self.gateway = Gateway(USER, SECRET, [f'127.0.0.1:{self.port}'], header_timeout=0.2, idle_timeout=0.5)
        self.server = await asyncio.start_server(self.gateway.handle, '127.0.0.1', 0, limit=MAX_HEADER)
        self.proxy = self.server.sockets[0].getsockname()[1]

    async def asyncTearDown(self):
        self.server.close(); self.upstream.close()
        await self.server.wait_closed(); await self.upstream.wait_closed()
        for writer in self.writers: writer.close()
        await asyncio.sleep(0.03)

    async def connect(self, data):
        reader, writer = await asyncio.open_connection('127.0.0.1', self.proxy)
        writer.write(data); await writer.drain()
        response = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 1)
        return reader, writer, response

    async def test_inner_tls_bytes_pass_without_proxy_credentials(self):
        reader, writer, response = await self.connect(request(f'127.0.0.1:{self.port}'))
        self.assertIn(b'200 Connection Established', response)
        payload = b'\x16\x03\x01\x00\x05hello' + os.urandom(200000)
        writer.write(payload); await writer.drain()
        self.assertEqual(await asyncio.wait_for(reader.readexactly(len(payload)), 2), payload)
        self.assertNotIn(AUTH, b''.join(self.received))
        writer.close(); await writer.wait_closed()

    async def test_denied_credentials_never_open_upstream(self):
        reader, writer, response = await self.connect(request(f'127.0.0.1:{self.port}', b'Basic bad'))
        self.assertIn(b'407 Proxy Authentication Required', response)
        self.assertEqual(self.connections, 0)
        writer.close(); await writer.wait_closed()

    async def test_unlisted_target_never_opened(self):
        reader, writer, response = await self.connect(request('127.0.0.1:22'))
        self.assertIn(b'403 Forbidden', response); self.assertEqual(self.connections, 0)
        writer.close(); await writer.wait_closed()

    async def test_plaintext_inner_protocol_is_rejected_without_forwarding(self):
        reader, writer, response = await self.connect(request(f'127.0.0.1:{self.port}'))
        writer.write(b'GET / HTTP/1.1\r\n\r\n'); await writer.drain()
        self.assertEqual(await asyncio.wait_for(reader.read(), 1), b'')
        self.assertEqual(self.received, [])
        writer.close(); await writer.wait_closed()

    async def test_split_headers_and_coalesced_tls_are_not_lost(self):
        reader, writer = await asyncio.open_connection('127.0.0.1', self.proxy)
        data = request(f'127.0.0.1:{self.port}')
        writer.write(data[:8]); await writer.drain()
        tls = b'\x16\x03\x03\x00\x03abc'
        writer.write(data[8:] + tls); await writer.drain()
        self.assertIn(b'200', await reader.readuntil(b'\r\n\r\n'))
        self.assertEqual(await asyncio.wait_for(reader.readexactly(len(tls)), 1), tls)
        writer.close(); await writer.wait_closed()

    async def test_missing_tls_and_idle_stream_close_without_reconnect(self):
        reader, writer, response = await self.connect(request(f'127.0.0.1:{self.port}'))
        self.assertEqual(await asyncio.wait_for(reader.read(), 1), b'')
        self.assertEqual(self.connections, 1)
        writer.close(); await writer.wait_closed()

    async def test_upstream_failure_is_502_and_not_retried(self):
        self.upstream.close(); await self.upstream.wait_closed()
        reader, writer, response = await self.connect(request(f'127.0.0.1:{self.port}'))
        self.assertIn(b'502 Bad Gateway', response)
        writer.close(); await writer.wait_closed()

    async def test_third_target_is_dialled_and_fourth_destination_is_not(self):
        dialled = []
        async def dial(host, port):
            dialled.append((host, port))
            return await asyncio.open_connection('127.0.0.1', self.port)
        self.gateway = Gateway(USER, SECRET, ['127.0.0.1:9443', '192.168.1.22:8883', '192.168.1.22:322'],
                               header_timeout=0.2, idle_timeout=0.5, dial=dial)
        self.server.close(); await self.server.wait_closed()
        self.server = await asyncio.start_server(self.gateway.handle, '127.0.0.1', 0, limit=MAX_HEADER)
        self.proxy = self.server.sockets[0].getsockname()[1]
        reader, writer, response = await self.connect(request('192.168.1.22:322'))
        self.assertIn(b'200 Connection Established', response)
        tls = b'\x16\x03\x03\x00\x05hello'
        writer.write(tls); await writer.drain()
        self.assertEqual(await asyncio.wait_for(reader.readexactly(len(tls)), 1), tls)
        writer.close(); await writer.wait_closed()
        reader, writer, response = await self.connect(request('192.168.1.22:554'))
        self.assertIn(b'403 Forbidden', response)
        writer.close(); await writer.wait_closed()
        self.assertEqual(dialled, [('192.168.1.22', 322)])

    async def test_connection_budget_fails_closed(self):
        self.gateway.budget = 0
        reader, writer, response = await self.connect(request(f'127.0.0.1:{self.port}'))
        self.assertIn(b'503 Service Unavailable', response); self.assertEqual(self.connections, 0)
        writer.close(); await writer.wait_closed()


if __name__ == '__main__': unittest.main()
