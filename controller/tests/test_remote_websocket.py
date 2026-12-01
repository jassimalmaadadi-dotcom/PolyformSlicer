import asyncio
import contextlib
import os
import unittest
from websockets.asyncio.client import connect
from websockets.exceptions import InvalidStatus, ConnectionClosed
from controller.remote_access import Gateway, credentials, MAX_HEADER
from controller.remote_websocket import WebSocketGateway, PATH, PROTOCOL
from controller.websocket_flow import packet, unpack, pump, MAX_PAYLOAD

USER = 'synthetic-client-0001'
SECRET = 'a' * 64
AUTH = credentials(USER, SECRET).decode()

class FrameTests(unittest.TestCase):
    def test_roundtrip_and_reject_oversized_text_unknown_and_zero(self):
        self.assertEqual(unpack(packet(0, 1, b'hello')), (0, 1, b'hello'))
        self.assertEqual(unpack(packet(1, 1)), (1, 1, b''))
        for data in ['text', b'', b'\x00\x00\x00\x00\x00x', b'\x02\x00\x00\x00\x01x',
                     b'\x01\x00\x00\x00\x01x', b'\x00\x00\x00\x00\x01', b'a'*65537]:
            with self.subTest(data=str(type(data))):
                with self.assertRaises(ValueError): unpack(data)

class WebSocketWireTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.connections = 0
        self.received = bytearray()
        async def echo(reader, writer):
            self.connections += 1
            try:
                while data := await reader.read(65536):
                    self.received.extend(data); writer.write(data); await writer.drain()
            finally: writer.close()
        self.origin = await asyncio.start_server(echo, '127.0.0.1', 0)
        self.port = self.origin.sockets[0].getsockname()[1]
        self.gateway = Gateway(USER, SECRET, [f'127.0.0.1:{self.port}'], header_timeout=.3, idle_timeout=1)
        self.tcp = await asyncio.start_server(self.gateway.handle, '127.0.0.1', 0, limit=MAX_HEADER)
        self.carrier = WebSocketGateway(self.gateway, self.tcp.sockets[0].getsockname()[1], idle_timeout=1)
        self.server = await self.carrier.listen()
        self.url = f'ws://127.0.0.1:{self.server.sockets[0].getsockname()[1]}{PATH}'

    async def asyncTearDown(self):
        self.server.close(); await self.server.wait_closed()
        self.tcp.close(); self.origin.close()
        await self.tcp.wait_closed(); await self.origin.wait_closed()

    def client(self, auth=AUTH, **kwargs):
        return connect(self.url, additional_headers={'Authorization': auth}, subprotocols=[PROTOCOL], compression=None, proxy=None, **kwargs)

    def request(self, target=None):
        target = target or f'127.0.0.1:{self.port}'
        return f'CONNECT {target} HTTP/1.1\r\nHost: {target}\r\nProxy-Authorization: {AUTH}\r\n\r\n'.encode()

    async def test_wrong_credential_and_browser_never_open_local_socket(self):
        for auth, options, status in [('Basic wrong', {}, 401), (AUTH, {'origin':'https://evil.example'}, 403)]:
            with self.assertRaises(InvalidStatus) as raised:
                async with self.client(auth, **options): pass
            self.assertEqual(raised.exception.response.status_code, status)
        self.assertEqual(self.gateway.active, 0); self.assertEqual(self.connections, 0)

    async def test_real_stream_coalescing_inner_tls_and_no_credential_forwarding(self):
        async with self.client() as ws:
            await ws.send(packet(0, 1, self.request()))
            ack = False; response = False
            for _ in range(2):
                kind, sequence, data = unpack(await ws.recv())
                if kind == 1: ack = True
                else:
                    self.assertTrue(data.startswith(b'HTTP/1.1 200'))
                    await ws.send(packet(1, sequence)); response = True
            self.assertTrue(ack and response)
            data = b'\x16\x03\x03\x00\x05hello'
            await ws.send(packet(0, 2, data))
            echoed = bytearray()
            while len(echoed) < len(data):
                kind, sequence, payload = unpack(await ws.recv())
                if kind == 0: echoed.extend(payload); await ws.send(packet(1, sequence))
            self.assertEqual(echoed, data)
            self.assertNotIn(AUTH.encode(), self.received)
        self.assertEqual(self.connections, 1)

    async def test_wrong_target_rejected_no_dial(self):
        async with self.client() as ws:
            await ws.send(packet(0, 1, self.request('127.0.0.1:22')))
            while True:
                kind, seq, data = unpack(await ws.recv())
                if kind == 0:
                    self.assertTrue(data.startswith(b'HTTP/1.1 403')); await ws.send(packet(1, seq)); break
        self.assertEqual(self.connections, 0)

    async def test_out_of_sequence_or_unexpected_ack_closes(self):
        for data in [packet(1, 99), packet(0, 2, b'bad'), 'text']:
            async with self.client() as ws:
                await ws.send(data)
                with self.assertRaises(ConnectionClosed): await ws.recv()
        self.assertEqual(self.connections, 0)

    async def test_lost_reply_does_not_replay_or_reconnect_origin(self):
        async with self.client() as ws:
            await ws.send(packet(0, 1, self.request()))
            for _ in range(2):
                kind, seq, data = unpack(await ws.recv())
                if kind == 0: await ws.send(packet(1, seq))
            payload = b'\x16\x03\x03\x00\x04once'
            await ws.send(packet(0, 2, payload))
            await ws.recv()
        await asyncio.sleep(.05)
        self.assertEqual(self.connections, 1)
        self.assertEqual(bytes(self.received), payload)

    async def test_gateway_reply_waits_for_ack_before_more_upstream_bytes(self):
        async with self.client() as ws:
            await ws.send(packet(0, 1, self.request()))
            response = None
            for _ in range(2):
                kind, seq, data = unpack(await ws.recv())
                if kind == 0: response = seq
            await ws.send(packet(0, 2, b'\x16\x03\x03\x00\x04once'))
            self.assertEqual(unpack(await ws.recv())[0], 1)
            with self.assertRaises(asyncio.TimeoutError): await asyncio.wait_for(ws.recv(), .05)
            await ws.send(packet(1, response))
            self.assertEqual(unpack(await ws.recv())[2], b'\x16\x03\x03\x00\x04once')

    async def test_one_way_upload_remains_live_then_truly_idle_stream_closes(self):
        # The origin deliberately sends no response until the whole upload is
        # consumed. Total duration is four times both relay idle deadlines.
        tls = b'\x16\x03\x03\x00\x05hello'
        body = b'x' * 1024
        received = []
        async def sink(reader, writer):
            try:
                received.append(await reader.readexactly(len(tls) + 20 * len(body)))
                writer.write(b'complete'); await writer.drain()
                await reader.read()
            finally: writer.close()
        sink_server = await asyncio.start_server(sink, '127.0.0.1', 0)
        port = sink_server.sockets[0].getsockname()[1]
        self.gateway.targets = frozenset({('127.0.0.1', port)})
        self.gateway.idle_timeout = self.carrier.idle_timeout = .2
        try:
            async with self.client() as ws:
                await ws.send(packet(0, 1, self.request(f'127.0.0.1:{port}')))
                for _ in range(2):
                    kind, seq, data = unpack(await ws.recv())
                    if kind == 0: self.assertIn(b'200', data); await ws.send(packet(1, seq))
                reply = b''
                for index in range(20):
                    await ws.send(packet(0, index + 2, (tls if index == 0 else b'') + body))
                    while True:
                        kind, seq, data = unpack(await asyncio.wait_for(ws.recv(), .5))
                        if kind == 1: break
                        reply += data; await ws.send(packet(1, seq))
                    await asyncio.sleep(.04)
                while not reply:
                    kind, seq, data = unpack(await asyncio.wait_for(ws.recv(), .5))
                    if kind == 0: reply += data; await ws.send(packet(1, seq))
                self.assertEqual(reply, b'complete')
                self.assertEqual(received, [tls + body * 20])
                with self.assertRaises(ConnectionClosed):
                    await asyncio.wait_for(ws.recv(), .7)
        finally:
            sink_server.close(); await sink_server.wait_closed()

    async def test_one_way_download_survives_silent_upload_direction(self):
        tls = b'\x16\x03\x03\x00\x05hello'
        async def source(reader, writer):
            try:
                await reader.readexactly(len(tls))
                for _ in range(20):
                    writer.write(b'y' * 1024); await writer.drain(); await asyncio.sleep(.04)
                await reader.read()
            finally: writer.close()
        source_server = await asyncio.start_server(source, '127.0.0.1', 0)
        port = source_server.sockets[0].getsockname()[1]
        self.gateway.targets = frozenset({('127.0.0.1', port)})
        self.gateway.idle_timeout = self.carrier.idle_timeout = .2
        try:
            async with self.client() as ws:
                await ws.send(packet(0, 1, self.request(f'127.0.0.1:{port}')))
                for _ in range(2):
                    kind, seq, data = unpack(await ws.recv())
                    if kind == 0: await ws.send(packet(1, seq))
                await ws.send(packet(0, 2, tls))
                received = bytearray()
                while len(received) < 20 * 1024:
                    kind, seq, data = unpack(await asyncio.wait_for(ws.recv(), .5))
                    if kind == 0: received.extend(data); await ws.send(packet(1, seq))
                self.assertEqual(received, b'y' * (20 * 1024))
        finally:
            source_server.close(); await source_server.wait_closed()


class FakeWebSocket:
    """In-memory carrier. Sent frames are recorded or handed to a relay."""
    def __init__(self, forward=None):
        self.inbox = asyncio.Queue()
        self.sent = []
        self.forward = forward

    async def recv(self):
        return await self.inbox.get()

    async def send(self, data):
        self.sent.append(data)
        if self.forward: self.forward(data)
        await asyncio.sleep(0)

    def data_sequences(self):
        return [unpack(item)[1] for item in self.sent if unpack(item)[0] == 0]


class MemoryWriter:
    def __init__(self): self.data = bytearray()
    def write(self, data): self.data.extend(data)
    async def drain(self): await asyncio.sleep(0)


class CheckingRelay:
    """Enforces the worker's per-direction window and in-order ACK rules."""
    def __init__(self, window):
        self.window = window
        self.sent = {'a': 0, 'b': 0}; self.acked = {'a': 0, 'b': 0}; self.peak = {'a': 0, 'b': 0}
        self.ends = {'a': FakeWebSocket(lambda data: self.relay('a', data)),
                     'b': FakeWebSocket(lambda data: self.relay('b', data))}

    def relay(self, side, data):
        other = 'b' if side == 'a' else 'a'
        kind, sequence, _ = unpack(data)
        if kind == 0:
            if sequence != self.sent[side] + 1 or sequence - self.acked[side] > self.window:
                raise AssertionError('relay_window_violation')
            self.sent[side] = sequence
            self.peak[side] = max(self.peak[side], sequence - self.acked[side])
        elif sequence != self.acked[other] + 1 or sequence > self.sent[other]:
            raise AssertionError('relay_ack_violation')
        else:
            self.acked[other] = sequence
        self.ends[other].inbox.put_nowait(data)


class PumpWindowTests(unittest.IsolatedAsyncioTestCase):
    async def start(self, window, frames, *, eof=False):
        ws, reader, writer = FakeWebSocket(), asyncio.StreamReader(), MemoryWriter()
        reader.feed_data(b'x' * (MAX_PAYLOAD * frames))
        if eof: reader.feed_eof()
        task = asyncio.create_task(pump(ws, reader, writer, timeout=2, lifetime=10, window=window))
        self.addAsyncCleanup(self.stop, task)
        await self.settle()
        return ws, reader, writer, task

    async def stop(self, task):
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)

    async def settle(self):
        for _ in range(20): await asyncio.sleep(0)

    async def test_window_one_keeps_one_outstanding_frame(self):
        ws, reader, writer, task = await self.start(1, 3)
        self.assertEqual(ws.data_sequences(), [1])
        ws.inbox.put_nowait(packet(1, 1)); await self.settle()
        self.assertEqual(ws.data_sequences(), [1, 2])
        ws.inbox.put_nowait(packet(1, 2)); await self.settle()
        self.assertEqual(ws.data_sequences(), [1, 2, 3])
        self.assertFalse(task.done())

    async def test_window_eight_pipelines_and_slides_per_ack(self):
        ws, reader, writer, task = await self.start(8, 10)
        self.assertEqual(ws.data_sequences(), list(range(1, 9)))
        ws.inbox.put_nowait(packet(1, 1)); await self.settle()
        self.assertEqual(ws.data_sequences(), list(range(1, 10)))
        ws.inbox.put_nowait(packet(1, 2)); await self.settle()
        self.assertEqual(ws.data_sequences(), list(range(1, 11)))
        self.assertTrue(all(len(unpack(item)[2]) == MAX_PAYLOAD for item in ws.sent))

    async def test_end_of_stream_waits_for_every_ack(self):
        ws, reader, writer, task = await self.start(8, 3, eof=True)
        self.assertEqual(ws.data_sequences(), [1, 2, 3])
        for sequence in (1, 2):
            ws.inbox.put_nowait(packet(1, sequence)); await self.settle()
            self.assertFalse(task.done())
        ws.inbox.put_nowait(packet(1, 3)); await self.settle()
        self.assertTrue(task.done()); self.assertIsNone(task.result())

    async def test_out_of_order_duplicate_or_unexpected_ack_closes(self):
        for window, acks in [(8, [2]), (8, [1, 1]), (8, [1, 3]), (8, [1, 2, 3, 4]),
                             (1, [2]), (1, [1, 1]), (1, [0x7fffffff])]:
            with self.subTest(window=window, acks=acks):
                ws, reader, writer, task = await self.start(window, 3)
                for sequence in acks:
                    ws.inbox.put_nowait(packet(1, sequence)); await self.settle()
                    if task.done(): break
                self.assertTrue(task.done())
                with self.assertRaisesRegex(ValueError, 'unexpected_ack'): task.result()
        ws, reader, writer, task = await self.start(8, 0)
        ws.inbox.put_nowait(packet(1, 1)); await self.settle()
        with self.assertRaisesRegex(ValueError, 'unexpected_ack'): task.result()

    async def test_window_eight_receiver_acks_each_frame_in_order_after_drain(self):
        ws, reader, writer, task = await self.start(8, 0)
        for sequence in range(1, 9): ws.inbox.put_nowait(packet(0, sequence, bytes([sequence])))
        await self.settle()
        self.assertEqual(bytes(writer.data), bytes(range(1, 9)))
        self.assertEqual([unpack(item)[:2] for item in ws.sent], [(1, n) for n in range(1, 9)])
        ws.inbox.put_nowait(packet(0, 10, b'gap')); await self.settle()
        with self.assertRaisesRegex(ValueError, 'unexpected_sequence'): task.result()

    async def test_only_v1_and_v2_windows_are_accepted(self):
        for window in (0, 2, 9, True, 8.0, None):
            with self.subTest(window=window), self.assertRaisesRegex(ValueError, 'invalid_window'):
                await pump(FakeWebSocket(), asyncio.StreamReader(), MemoryWriter(), window=window)

    async def test_bidirectional_transfer_through_enforcing_relay(self):
        for window in (1, 8):
            with self.subTest(window=window):
                relay = CheckingRelay(window)
                payloads = {side: os.urandom(MAX_PAYLOAD * 20 + 123) for side in 'ab'}
                readers, writers = {}, {}
                for side in 'ab':
                    readers[side] = asyncio.StreamReader(); readers[side].feed_data(payloads[side])
                    writers[side] = MemoryWriter()
                tasks = [asyncio.create_task(pump(relay.ends[side], readers[side], writers[side],
                                                  timeout=2, lifetime=10, window=window)) for side in 'ab']
                try:
                    async def delivered():
                        while (len(writers['a'].data) < len(payloads['b']) or
                               len(writers['b'].data) < len(payloads['a'])):
                            self.assertFalse(any(task.done() for task in tasks))
                            await asyncio.sleep(0)
                    await asyncio.wait_for(delivered(), 5)
                    for side in 'ab': readers[side].feed_eof()
                    await asyncio.wait_for(asyncio.gather(*tasks), 5)
                finally:
                    for task in tasks: task.cancel()
                    await asyncio.gather(*tasks, return_exceptions=True)
                self.assertEqual(bytes(writers['a'].data), payloads['b'])
                self.assertEqual(bytes(writers['b'].data), payloads['a'])
                # The relay itself refuses more than `window`; v2 must really pipeline.
                for side in 'ab':
                    if window == 1: self.assertEqual(relay.peak[side], 1)
                    else: self.assertGreater(relay.peak[side], 1)
                self.assertEqual(relay.acked, relay.sent)

# REL002: real production pump/wrapper, virtual monotonic clock only.
from unittest.mock import patch,AsyncMock,MagicMock
from controller import websocket_flow as _flow
from controller import remote_websocket as _carrier
from controller import remote_websocket_connector as _connector

class RelayLifetimeTests(unittest.IsolatedAsyncioTestCase):
 async def asyncSetUp(self):
  self.loop=asyncio.get_running_loop();self.loop.set_debug(False);self.old_time=self.loop.time;self.now=self.old_time();self.loop.time=lambda:self.now;self.tasks=[]
 async def asyncTearDown(self):
  for t in self.tasks:t.cancel()
  await asyncio.gather(*self.tasks,return_exceptions=True);self.loop.time=self.old_time
 async def settle(self):
  for _ in range(30):await asyncio.sleep(0)
 async def start(self,window=8,tunnel=False,connector=False,**kwargs):
  ws,reader,writer=FakeWebSocket(),asyncio.StreamReader(),MemoryWriter()
  if tunnel or connector:
   ws.subprotocol=_connector.PROTOCOL_V2 if connector else PROTOCOL
   async def close():pass
   ws.close=close;writer.close=lambda:None;writer.wait_closed=close
   if connector:
    ws.inbox.put_nowait('paired-v2')
    client=_connector.WebSocketConnector('wss://fixture.example/studio/v1/host','Basic Zml4dHVyZTpwYXNz',12345,pool_size=1)
    context=MagicMock();context.__aenter__=AsyncMock(return_value=ws);context.__aexit__=AsyncMock(return_value=False)
    async def owned():
     with patch.object(_connector,'ExactEndpointConnect',return_value=context),patch.object(_connector.asyncio,'open_connection',new=AsyncMock(return_value=(reader,writer))),patch.object(_connector,'report'):
      return await client.serve_one()
   else:
    gateway=Gateway(USER,SECRET,['127.0.0.1:9443'])
    wrapper=_carrier.WebSocketGateway(gateway,12345)
    async def owned():
     with patch.object(_carrier.asyncio,'open_connection',new=AsyncMock(return_value=(reader,writer))):
      await wrapper.handle(ws)
   task=asyncio.create_task(owned())
  else:task=asyncio.create_task(pump(ws,reader,writer,window=window,**kwargs))
  self.tasks.append(task);await self.settle();return ws,reader,writer,task
 async def active(self,window,tunnel=False,connector=False):
  ws,reader,writer,t=await self.start(window,tunnel=tunnel,connector=connector)
  for seq in range(1,63):
   self.now+=30;await self.settle()
   self.assertFalse(t.done(),'actual pump stopped at '+str(seq*30)+'s')
   ws.inbox.put_nowait(packet(0,seq,b'x'));await self.settle()
   self.assertFalse(t.done())
   self.assertEqual(unpack(ws.sent[-1])[:2],(1,seq))
  self.assertEqual(bytes(writer.data),b'x'*62)
 async def test_active31min_v1(self):await self.active(1)
 async def test_active31min_v2(self):await self.active(8)
 async def test_named_tunnel_active31min(self):await self.active(1,tunnel=True)
 async def test_mac_wss_connector_active31min(self):await self.active(8,connector=True)
 async def test_idle90s_still_times_out_and_joins_children(self):
  _,_,_,t=await self.start();self.now+=91;await self.settle();self.assertTrue(t.done())
  with self.assertRaises(asyncio.TimeoutError):t.result()
 async def test_explicit_finite_lifetime_remains_honored(self):
  ws,_,_,t=await self.start(lifetime=1800)
  for seq in range(1,62):
   self.now+=30;await self.settle()
   if t.done():break
   ws.inbox.put_nowait(packet(0,seq,b'x'));await self.settle()
  self.assertTrue(t.done());self.assertIsNone(t.result())
 async def test_candidate_byte_bound_both_directions_no_replay(self):
  if not hasattr(_flow,'MAX_STREAM_BYTES'):
   self.skipTest('baseline pump lacks independent byte cap; worker cap remains')
  self.assertEqual(_flow.MAX_STREAM_BYTES,2*1024*1024*1024)
  original=_flow.MAX_STREAM_BYTES;_flow.MAX_STREAM_BYTES=12 # stricter scaled cap: two6B frames
  try:
   ws,_,writer,t=await self.start()
   for seq in (1,2):ws.inbox.put_nowait(packet(0,seq,b'x'));await self.settle();self.assertFalse(t.done())
   ws.inbox.put_nowait(packet(0,3,b'x'));await self.settle()
   with self.assertRaisesRegex(ValueError,'stream_byte_budget'):t.result()
   self.assertEqual(bytes(writer.data),b'xx')
   ws,reader,_,t=await self.start();reader.feed_data(b'x');await self.settle();ws.inbox.put_nowait(packet(1,1));await self.settle();reader.feed_data(b'y');await self.settle();ws.inbox.put_nowait(packet(1,2));await self.settle();reader.feed_data(b'z');await self.settle()
   with self.assertRaisesRegex(ValueError,'stream_byte_budget'):t.result()
   self.assertEqual(ws.data_sequences(),[1,2])
  finally:_flow.MAX_STREAM_BYTES=original
 async def test_cancel_joins_all_pump_children(self):
  _,_,_,t=await self.start();before={x for x in asyncio.all_tasks()if x is not asyncio.current_task()};self.assertIn(t,before);t.cancel();await asyncio.gather(t,return_exceptions=True)
  self.assertTrue(all(x.done()for x in before))


if __name__ == '__main__': unittest.main()
