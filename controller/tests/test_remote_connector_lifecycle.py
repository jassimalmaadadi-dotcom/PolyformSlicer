import asyncio
import contextlib
import errno
import hashlib
import io
import os
import ssl
import subprocess
import unittest
import json
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, Mock, patch
from controller import remote_websocket_connector as connector


class ConnectorExitTests(unittest.TestCase):
    def invoke(self, error):
        with patch('sys.argv', ['remote', '--gateway-config', '/unused/gateway', '--host-config', '/unused/host']), \
             patch.object(connector, 'run', new=lambda *args: None), \
             patch.object(connector.asyncio, 'run', side_effect=error), \
             contextlib.redirect_stderr(io.StringIO()):
            connector.main()

    def test_transient_listener_failure_requests_launchd_restart(self):
        with self.assertRaises(SystemExit) as result:
            self.invoke(OSError(errno.ENOBUFS, 'synthetic listener exhaustion'))
        self.assertNotEqual(result.exception.code, 0)

    def test_authentication_trust_and_configuration_failures_do_not_restart_loop(self):
        for error in [connector.TerminalConnectorError('rejected'),
                      ssl.SSLCertVerificationError('synthetic trust failure'),
                      ValueError('invalid configuration')]:
            with self.subTest(error=type(error).__name__):
                self.assertIsNone(self.invoke(error))



def quiet_report(test):
    # The service log line is asserted where it matters; keep test output clean.
    patcher = patch.object(connector, 'report')
    test.report = patcher.start()
    test.addCleanup(patcher.stop)


class ConnectorSlotTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self): quiet_report(self)

    async def run_slot(self, outcomes):
        client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host',
                                               'Basic Zml4dHVyZTpwYXNz', 12345, pool_size=1)
        stop = connector.TerminalConnectorError('test_stop')
        with patch.object(client, 'serve_one', new=AsyncMock(side_effect=[*outcomes, stop])) as serve, \
             patch.object(connector.asyncio, 'sleep', new=AsyncMock()) as sleep:
            with self.assertRaises(connector.TerminalConnectorError):
                await client.run()
        return serve.await_count, [call.args[0] for call in sleep.await_args_list]

    async def test_fast_served_stream_rearms_without_retry_sleep(self):
        # Both streams complete in the same event-loop turn; duration is irrelevant.
        calls, sleeps = await self.run_slot([True, True])
        self.assertEqual(calls, 3)
        self.assertEqual(sleeps, [0])

    async def test_empty_return_retains_backoff(self):
        calls, sleeps = await self.run_slot([False, False])
        self.assertEqual(calls, 3)
        self.assertEqual(sleeps, [0, 1, 1])

    async def test_transient_failures_back_off_before_retry(self):
        calls, sleeps = await self.run_slot([OSError('synthetic'), OSError('synthetic')])
        self.assertEqual(calls, 3)
        self.assertEqual(sleeps, [0, 2, 4])

    async def test_authorization_failure_is_terminal_without_retry(self):
        for status in (401, 403):
            with self.subTest(status=status):
                calls, sleeps = await self.run_slot([
                    connector.InvalidStatus(SimpleNamespace(status_code=status))])
                self.assertEqual(calls, 1)
                self.assertEqual(sleeps, [0])

    async def test_health_file_reports_not_ready_after_the_connector_stops(self):
        # Real sleeps: the heartbeat must yield to the slots and stop with them.
        with tempfile.TemporaryDirectory() as directory:
            health = Path(directory).resolve() / 'connector-health.json'
            client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host',
                                                   'Basic Zml4dHVyZTpwYXNz', 12345, pool_size=1, health_path=health)
            stop = connector.TerminalConnectorError('test_stop')
            with patch.object(client, 'serve_one', new=AsyncMock(side_effect=[stop])):
                with self.assertRaises(connector.TerminalConnectorError):
                    await asyncio.wait_for(client.run(), 5)
            state = json.loads(health.read_bytes())
            self.assertIs(state['ready'], False)
            self.assertEqual(set(state), {'build_id', 'ready', 'pid', 'updated'})
            self.assertEqual([p.name for p in health.parent.iterdir()], [health.name])

    async def test_live_health_publishes_mobile_tunnels_even_without_a_ready_relay_carrier(self):
        import time
        import uuid
        from controller.server.service import MobileConnections
        presence = MobileConnections(time.monotonic)
        handle = presence.open_tunnel('ipad',str(uuid.uuid4()))
        presence.flowing(handle)
        with tempfile.TemporaryDirectory() as directory:
            health = Path(directory).resolve() / 'connector-health.json'
            client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host',
                'Basic Zml4dHVyZTpwYXNz',12345,pool_size=1,health_path=health,mobile_connections=presence)
            gate = asyncio.Event()
            async def stand_by(*_):
                await gate.wait()
            with patch.object(client,'serve_one',new=stand_by):
                task = asyncio.create_task(client.run())
                try:
                    for _ in range(100):
                        if health.exists(): break
                        await asyncio.sleep(.02)
                    active = json.loads(health.read_bytes())
                    self.assertFalse(active['ready'])
                    self.assertEqual(active['mobile_connections']['ipad']['state'],'connected')
                    self.assertEqual(active['mobile_connections']['iphone']['state'],'unreported')
                    presence.close_tunnel(handle)
                    for _ in range(65):
                        await asyncio.sleep(.1)
                        active = json.loads(health.read_bytes())
                        if active['mobile_connections']['ipad']['state'] == 'not_connected': break
                    self.assertEqual(active['mobile_connections']['ipad']['state'],'not_connected')
                finally:
                    task.cancel()
                    await asyncio.gather(task, return_exceptions=True)
            self.assertNotIn('mobile_connections',json.loads(health.read_bytes()))

    async def test_serve_one_reports_served_stream_and_closes_local_writer(self):
        client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host',
                                               'Basic Zml4dHVyZTpwYXNz', 12345, pool_size=1)
        ws = SimpleNamespace(subprotocol=connector.PROTOCOL, recv=AsyncMock(return_value='paired'))
        writer = SimpleNamespace(close=Mock(), wait_closed=AsyncMock())
        context = MagicMock()
        context.__aenter__ = AsyncMock(return_value=ws)
        context.__aexit__ = AsyncMock(return_value=False)
        ready = Mock()
        with patch.object(connector, 'ExactEndpointConnect', return_value=context), \
             patch.object(connector.asyncio, 'open_connection', new=AsyncMock(return_value=(object(), writer))), \
             patch.object(connector, 'pump', new=AsyncMock()) as pump:
            self.assertIs(await client.serve_one(ready), True)
        ready.assert_called_once_with()
        pump.assert_awaited_once()
        writer.close.assert_called_once_with()
        writer.wait_closed.assert_awaited_once_with()

    async def test_idle_lease_reports_no_served_stream_without_local_dial(self):
        client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host',
                                               'Basic Zml4dHVyZTpwYXNz', 12345, pool_size=1)
        ws = SimpleNamespace(subprotocol=connector.PROTOCOL,
                             recv=AsyncMock(side_effect=asyncio.TimeoutError))
        context = MagicMock()
        context.__aenter__ = AsyncMock(return_value=ws)
        context.__aexit__ = AsyncMock(return_value=False)
        with patch.object(connector, 'ExactEndpointConnect', return_value=context), \
             patch.object(connector.asyncio, 'open_connection', new=AsyncMock()) as dial:
            self.assertIs(await client.serve_one(), False)
        dial.assert_not_awaited()


class ConnectorStreamVersionTests(unittest.IsolatedAsyncioTestCase):
    BOTH = [connector.PROTOCOL_V2, connector.PROTOCOL]

    def setUp(self): quiet_report(self)

    def client(self):
        return connector.WebSocketConnector('wss://fixture.example/studio/v1/host',
                                            'Basic Zml4dHVyZTpwYXNz', 12345, pool_size=1)

    @staticmethod
    def context(ws=None, error=None):
        value = MagicMock()
        value.__aenter__ = AsyncMock(return_value=ws, side_effect=error)
        value.__aexit__ = AsyncMock(return_value=False)
        return value

    async def serve(self, subprotocol, greeting):
        client = self.client()
        ws = SimpleNamespace(subprotocol=subprotocol, recv=AsyncMock(return_value=greeting))
        writer = SimpleNamespace(close=Mock(), wait_closed=AsyncMock())
        with patch.object(connector, 'ExactEndpointConnect', return_value=self.context(ws)) as endpoint, \
             patch.object(connector.asyncio, 'open_connection', new=AsyncMock(return_value=(object(), writer))) as dial, \
             patch.object(connector, 'pump', new=AsyncMock()) as pump:
            try:
                return await client.serve_one(), pump, dial, endpoint
            except connector.TerminalConnectorError as error:
                return error, pump, dial, endpoint

    async def test_offers_v2_then_v1_and_maps_greeting_to_window(self):
        for subprotocol, greeting, window in [(connector.PROTOCOL_V2, 'paired-v2', 8),
                                              (connector.PROTOCOL_V2, 'paired', 1),
                                              (connector.PROTOCOL, 'paired', 1)]:
            with self.subTest(subprotocol=subprotocol, greeting=greeting):
                result, pump, dial, endpoint = await self.serve(subprotocol, greeting)
                self.assertIs(result, True)
                self.assertEqual(endpoint.call_args.kwargs['subprotocols'], self.BOTH)
                pump.assert_awaited_once()
                self.assertEqual(pump.await_args.kwargs, {'window': window})

    async def test_unknown_or_inconsistent_greeting_is_invalid_pairing_without_dial(self):
        for subprotocol, greeting in [(connector.PROTOCOL, 'paired-v2'), (connector.PROTOCOL_V2, 'paired-v3'),
                                      (connector.PROTOCOL_V2, b'paired'), (connector.PROTOCOL_V2, b'paired-v2'),
                                      (connector.PROTOCOL_V2, 'PAIRED'), (connector.PROTOCOL_V2, '')]:
            with self.subTest(subprotocol=subprotocol, greeting=greeting):
                result, pump, dial, endpoint = await self.serve(subprotocol, greeting)
                self.assertIsInstance(result, connector.TerminalConnectorError)
                self.assertEqual(str(result), 'invalid_pairing')
                dial.assert_not_awaited(); pump.assert_not_awaited()

    async def test_unoffered_subprotocol_is_rejected(self):
        for subprotocol in (None, 'studio-stream-v3'):
            with self.subTest(subprotocol=subprotocol):
                result, pump, dial, endpoint = await self.serve(subprotocol, 'paired')
                self.assertEqual(str(result), 'invalid_protocol')
                dial.assert_not_awaited()

    async def test_v2_refusal_with_403_retries_once_with_v1_and_stays_on_v1(self):
        client = self.client()
        ws = SimpleNamespace(subprotocol=connector.PROTOCOL, recv=AsyncMock(return_value='paired'))
        writer = SimpleNamespace(close=Mock(), wait_closed=AsyncMock())
        refused = connector.InvalidStatus(SimpleNamespace(status_code=403))
        with patch.object(connector, 'ExactEndpointConnect',
                          side_effect=[self.context(error=refused), self.context(ws), self.context(ws)]) as endpoint, \
             patch.object(connector.asyncio, 'open_connection', new=AsyncMock(return_value=(object(), writer))), \
             patch.object(connector, 'pump', new=AsyncMock()) as pump:
            self.assertIs(await client.serve_one(), True)
            self.assertIs(await client.serve_one(), True)
        self.assertEqual([call.kwargs['subprotocols'] for call in endpoint.call_args_list],
                         [self.BOTH, [connector.PROTOCOL], [connector.PROTOCOL]])
        self.assertEqual([call.kwargs for call in pump.await_args_list], [{'window': 1}, {'window': 1}])
        self.assertFalse(client.offer_v2)

    async def test_v2_is_offered_again_after_the_retry_interval(self):
        # A relay upgraded while the connector runs is used without a restart;
        # a relay that still refuses v2 costs one refused handshake per interval.
        client = self.client()
        v1 = SimpleNamespace(subprotocol=connector.PROTOCOL, recv=AsyncMock(return_value='paired'))
        v2 = SimpleNamespace(subprotocol=connector.PROTOCOL_V2, recv=AsyncMock(return_value='paired-v2'))
        writer = SimpleNamespace(close=Mock(), wait_closed=AsyncMock())
        refused = lambda: self.context(error=connector.InvalidStatus(SimpleNamespace(status_code=403)))
        clock = [1000.0]
        with patch.object(connector.time, 'monotonic', side_effect=lambda: clock[0]), \
             patch.object(connector, 'ExactEndpointConnect',
                          side_effect=[refused(), self.context(v1), self.context(v1), refused(), self.context(v1),
                                       self.context(v2)]) as endpoint, \
             patch.object(connector.asyncio, 'open_connection', new=AsyncMock(return_value=(object(), writer))), \
             patch.object(connector, 'pump', new=AsyncMock()) as pump:
            self.assertIs(await client.serve_one(), True)            # refused, then v1
            clock[0] += connector.V2_RETRY_AFTER - 1
            self.assertFalse(client.offer_v2)
            self.assertIs(await client.serve_one(), True)            # still v1 only
            clock[0] += 1
            self.assertTrue(client.offer_v2)
            self.assertIs(await client.serve_one(), True)            # probe refused again, then v1
            self.assertFalse(client.offer_v2)
            clock[0] += connector.V2_RETRY_AFTER
            self.assertIs(await client.serve_one(), True)            # relay upgraded: v2
            self.assertTrue(client.offer_v2)
        self.assertEqual([call.kwargs['subprotocols'] for call in endpoint.call_args_list],
                         [self.BOTH, [connector.PROTOCOL], [connector.PROTOCOL], self.BOTH, [connector.PROTOCOL], self.BOTH])
        self.assertEqual([call.kwargs['window'] for call in pump.await_args_list], [1, 1, 1, 8])
        # The service log names each window change once, never an address.
        self.assertEqual([call.args for call in self.report.call_args_list],
                         [('relay_stream_window=1',), ('relay_stream_window=8',)])

    async def test_receive_queue_never_pauses_a_full_v2_window(self):
        # Data plus ACK frames in flight towards the Mac are at most two windows.
        self.assertGreaterEqual(connector.RECEIVE_QUEUE, 2 * max(connector.GREETINGS.values()))
        self.assertLessEqual(connector.RECEIVE_QUEUE * connector.CHUNK, 2 * 1024 * 1024)
        result, pump, dial, endpoint = await self.serve(connector.PROTOCOL_V2, 'paired-v2')
        self.assertIs(result, True)
        self.assertEqual(endpoint.call_args.kwargs['max_queue'], connector.RECEIVE_QUEUE)
        self.assertEqual(endpoint.call_args.kwargs['max_size'], connector.CHUNK)

    async def test_other_refusals_are_not_retried_and_v1_403_stays_terminal(self):
        for status in (401, 404, 503):
            with self.subTest(status=status):
                client = self.client()
                with patch.object(connector, 'ExactEndpointConnect',
                                  return_value=self.context(error=connector.InvalidStatus(SimpleNamespace(status_code=status)))) as endpoint:
                    with self.assertRaises(connector.InvalidStatus): await client.serve_one()
                self.assertEqual(endpoint.call_count, 1); self.assertTrue(client.offer_v2)
        client = self.client()
        refused = lambda: self.context(error=connector.InvalidStatus(SimpleNamespace(status_code=403)))
        with patch.object(connector, 'ExactEndpointConnect', side_effect=[refused(), refused()]) as endpoint, \
             patch.object(connector.asyncio, 'sleep', new=AsyncMock()):
            with self.assertRaisesRegex(connector.TerminalConnectorError, 'relay_rejected'): await client.run()
        self.assertEqual([call.kwargs['subprotocols'] for call in endpoint.call_args_list], [self.BOTH, [connector.PROTOCOL]])

    async def test_real_handshake_falls_back_when_an_old_relay_refuses_v2(self):
        from http import HTTPStatus
        from websockets.asyncio.client import connect as client_connect
        from websockets.asyncio.server import serve
        offers, accepted = [], []

        def admit(connection, request):
            # The deployed relay's rule: exactly v1, otherwise 403.
            offer = request.headers.get('Sec-WebSocket-Protocol'); offers.append(offer)
            if offer != connector.PROTOCOL: return connection.respond(HTTPStatus.FORBIDDEN, 'Forbidden\n')
            return None

        async def relay(ws):
            accepted.append(ws.subprotocol)
            await ws.send('paired')
            await ws.wait_closed()

        async def gateway(reader, writer):
            writer.close()  # The paired stream ends at once with no bytes.

        async with serve(relay, '127.0.0.1', 0, process_request=admit, subprotocols=[connector.PROTOCOL]) as server:
            local = await asyncio.start_server(gateway, '127.0.0.1', 0)
            url = f'ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/studio/v1/host'
            def endpoint(_, **kwargs):
                kwargs.pop('ssl')  # Plain loopback stands in for the verified relay.
                return client_connect(url, **kwargs)
            client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host', 'Basic Zml4dHVyZTpwYXNz',
                                                  local.sockets[0].getsockname()[1], pool_size=1)
            try:
                with patch.object(connector, 'ExactEndpointConnect', side_effect=endpoint):
                    self.assertIs(await asyncio.wait_for(client.serve_one(), 5), True)
                    self.assertIs(await asyncio.wait_for(client.serve_one(), 5), True)
            finally:
                local.close(); await local.wait_closed()
        self.assertEqual(offers, ['studio-stream-v2, studio-stream-v1', 'studio-stream-v1', 'studio-stream-v1'])
        self.assertEqual(accepted, ['studio-stream-v1', 'studio-stream-v1'])

    async def test_real_handshake_with_a_v2_relay_uses_paired_v2_window(self):
        from websockets.asyncio.client import connect as client_connect
        from websockets.asyncio.server import serve
        offers = []
        def admit(connection, request):
            offers.append(request.headers.get('Sec-WebSocket-Protocol'))
        async def relay(ws):
            await ws.send('paired-v2' if ws.subprotocol == connector.PROTOCOL_V2 else 'paired')
            await ws.wait_closed()
        async def gateway(reader, writer):
            writer.close()
        async with serve(relay, '127.0.0.1', 0, process_request=admit,
                         subprotocols=[connector.PROTOCOL_V2, connector.PROTOCOL]) as server:
            local = await asyncio.start_server(gateway, '127.0.0.1', 0)
            url = f'ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/studio/v1/host'
            def endpoint(_, **kwargs):
                kwargs.pop('ssl')
                return client_connect(url, **kwargs)
            client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host', 'Basic Zml4dHVyZTpwYXNz',
                                                  local.sockets[0].getsockname()[1], pool_size=1)
            real_pump = connector.pump
            windows = []
            async def recording_pump(*args, **kwargs):
                windows.append(kwargs['window']); return await real_pump(*args, **kwargs)
            try:
                with patch.object(connector, 'ExactEndpointConnect', side_effect=endpoint), \
                     patch.object(connector, 'pump', new=recording_pump):
                    self.assertIs(await asyncio.wait_for(client.serve_one(), 5), True)
            finally:
                local.close(); await local.wait_closed()
        self.assertEqual(offers, ['studio-stream-v2, studio-stream-v1'])
        self.assertEqual(windows, [8]); self.assertTrue(client.offer_v2)

    async def test_real_handshake_moves_to_v2_after_the_relay_is_upgraded(self):
        from http import HTTPStatus
        from websockets.asyncio.client import connect as client_connect
        from websockets.asyncio.server import serve
        offers, upgraded = [], [False]
        def admit(connection, request):
            offer = request.headers.get('Sec-WebSocket-Protocol'); offers.append(offer)
            if not upgraded[0] and offer != connector.PROTOCOL:
                return connection.respond(HTTPStatus.FORBIDDEN, 'Forbidden\n')
            return None
        async def relay(ws):
            await ws.send('paired-v2' if ws.subprotocol == connector.PROTOCOL_V2 else 'paired')
            await ws.wait_closed()
        async def gateway(reader, writer):
            writer.close()
        async with serve(relay, '127.0.0.1', 0, process_request=admit,
                         subprotocols=[connector.PROTOCOL_V2, connector.PROTOCOL]) as server:
            local = await asyncio.start_server(gateway, '127.0.0.1', 0)
            url = f'ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/studio/v1/host'
            def endpoint(_, **kwargs):
                kwargs.pop('ssl')
                return client_connect(url, **kwargs)
            client = connector.WebSocketConnector('wss://fixture.example/studio/v1/host', 'Basic Zml4dHVyZTpwYXNz',
                                                  local.sockets[0].getsockname()[1], pool_size=1)
            real_pump, windows = connector.pump, []
            async def recording_pump(*args, **kwargs):
                windows.append(kwargs['window']); return await real_pump(*args, **kwargs)
            try:
                with patch.object(connector, 'ExactEndpointConnect', side_effect=endpoint), \
                     patch.object(connector, 'pump', new=recording_pump):
                    self.assertIs(await asyncio.wait_for(client.serve_one(), 5), True)
                    upgraded[0] = True  # The relay is deployed; the connector keeps running.
                    self.assertIs(await asyncio.wait_for(client.serve_one(), 5), True)
                    client.v1_only_until -= connector.V2_RETRY_AFTER  # The retry interval has passed.
                    self.assertIs(await asyncio.wait_for(client.serve_one(), 5), True)
            finally:
                local.close(); await local.wait_closed()
        self.assertEqual(offers, ['studio-stream-v2, studio-stream-v1', 'studio-stream-v1', 'studio-stream-v1',
                                  'studio-stream-v2, studio-stream-v1'])
        self.assertEqual(windows, [1, 1, 8])


class PairingWildcardFixtureTests(unittest.TestCase):
    def test_wildcard_bind_generates_loadable_ipv4_and_local_alias_configs(self):
        from controller.cloudflare.prepare_pairing import prepare
        from controller.remote_access import load_config
        for bind in ('0.0.0.0', '::'):
            for tls_host in ('192.168.50.20', 'fixture.local'):
                with self.subTest(bind=bind, tls_host=tls_host), tempfile.TemporaryDirectory() as directory:
                    root = Path(directory).resolve()
                    worker = root / 'worker.json'
                    manifest = root / 'manifest.json'
                    printer = root / 'printer.json'
                    worker.write_text(json.dumps({'expectedPrinterSerial': 'SYNTHETIC'}))
                    # The v3 pairing carries the Mac's pinned certificate.
                    subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                                    '-subj', '/CN=synthetic-fixture', '-keyout', str(root / 'key.pem'),
                                    '-out', str(root / 'cert.pem')], check=True, capture_output=True, timeout=30)
                    for name in ('cert.pem', 'key.pem'): os.chmod(root / name, 0o600)
                    pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert((root / 'cert.pem').read_text())).hexdigest()
                    manifest.write_text(json.dumps({'worker_config': str(worker), 'tls_host': tls_host,
                        'port': 9443, 'bind': bind, 'cert': str(root / 'cert.pem'), 'key': str(root / 'key.pem'),
                        'certificate_pin': pin}))
                    printer.write_text(json.dumps({'serial': 'SYNTHETIC', 'host': '192.168.50.30'}))
                    output = root / 'output'
                    # The configuration fixture models an encrypted destination.
                    # Volume refusal is covered separately by PairingOutputGuardTests.
                    with contextlib.redirect_stdout(io.StringIO()), \
                         patch('controller.cloudflare.prepare_pairing._encrypted_destination', return_value=True):
                        prepare(manifest, printer, 'fixture.account.workers.dev', output)
                    gateway = load_config(output / 'gateway.json')
                    config = json.loads((output / 'gateway.json').read_text())
                    expected_ip = tls_host if tls_host != 'fixture.local' else '127.0.0.1'
                    self.assertIn(f'{expected_ip}:9443', config['targets'])
                    self.assertEqual(config['targets'][1:], ['192.168.50.30:8883', '192.168.50.30:322'])
                    self.assertIn(('192.168.50.30', 322), gateway.targets)
                    self.assertEqual(config['aliases'], {} if tls_host != 'fixture.local' else
                                     {'fixture.local:9443': '127.0.0.1:9443'})
                    self.assertIsNotNone(gateway)


if __name__ == '__main__': unittest.main()

