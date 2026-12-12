"""Synthetic TLS loopback only. No controller, official app or printer access."""
import asyncio
import contextlib
import hashlib
import json
import os
from pathlib import Path
import ssl
import subprocess
import tempfile
import unittest
from controller.remote_relay import CarrierBroker, OutboundConnector, AuthenticationError, frame, read_frame, close, private_config
from controller.remote_access import Gateway, credentials

ROUTE='synthetic-route-0001';HOST_SECRET='b'*64;APP_USER='synthetic-client-0001';APP_SECRET='a'*64

def request(target, auth=None):
    return b'CONNECT '+target.encode()+b' HTTP/1.1\r\nHost: '+target.encode()+b'\r\nProxy-Authorization: '+(auth or credentials(APP_USER,APP_SECRET))+b'\r\n\r\n'


class RelayTests(unittest.IsolatedAsyncioTestCase):
    async def test_cancellation_during_tls_close_is_not_swallowed_by_reconnect_loop(self):
        entered = asyncio.Event()
        future = asyncio.get_running_loop().create_future()
        class Writer:
            def close(self): pass
            async def wait_closed(self):
                entered.set(); await future
        task = asyncio.create_task(close(Writer()))
        await asyncio.wait_for(entered.wait(), 1)
        task.cancel()
        result = await asyncio.wait_for(asyncio.gather(task, return_exceptions=True), 1)
        self.assertIsInstance(result[0], asyncio.CancelledError)
        future.set_result(None)
    @classmethod
    def setUpClass(cls):
        cls.temp=tempfile.TemporaryDirectory();root=Path(cls.temp.name)
        cls.cert=root/'cert.pem';cls.key=root/'key.pem'
        cfg=root/'tls.cnf';cfg.write_text('[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\n')
        subprocess.run(['/usr/bin/openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1','-keyout',str(cls.key),'-out',str(cls.cert),'-config',str(cfg)],check=True,capture_output=True)
    @classmethod
    def tearDownClass(cls):cls.temp.cleanup()
    async def asyncSetUp(self):
        self.connections=0;self.received=[];self.servers=[];self.writers=[];self.tasks=[];self.brokers=[]
        self.server_tls=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);self.server_tls.load_cert_chain(self.cert,self.key)
        self.client_tls=ssl.create_default_context(cafile=str(self.cert))
        async def echo(reader,writer):
            self.connections+=1;self.writers.append(writer)
            try:
                while data:=await reader.read(65536):self.received.append(data);writer.write(data);await writer.drain()
            finally:await close(writer)
        upstream=await self.listen(echo);self.target='127.0.0.1:'+str(upstream)
        self.broker=CarrierBroker(ROUTE,HOST_SECRET,[self.target],connect_timeout=.3,idle_lease=2)
        self.brokers.append(self.broker)
        self.host_port=await self.listen(self.broker.accept_connector,tls=True)
        self.gateway=Gateway(APP_USER,APP_SECRET,[self.target],dial=self.broker.dial,connect_timeout=.5,header_timeout=.5,idle_timeout=.5)
        self.app_port=await self.listen(self.gateway.handle,tls=True)
    async def listen(self,handler,tls=False):
        server=await asyncio.start_server(handler,'127.0.0.1',0,ssl=self.server_tls if tls else None)
        self.servers.append(server);return server.sockets[0].getsockname()[1]
    def connector(self,**kw):
        return OutboundConnector('localhost',self.host_port,self.client_tls,ROUTE,HOST_SECRET,[self.target],idle_timeout=.5,**kw)
    async def start_host(self,connector=None):
        task=asyncio.create_task((connector or self.connector()).serve_one());self.tasks.append(task)
        for _ in range(100):
            if not self.broker.queue.empty():return task
            if task.done():task.result()
            await asyncio.sleep(.005)
        self.fail('carrier did not register')
    async def connect(self,target=None,auth=None):
        reader,writer=await asyncio.open_connection('localhost',self.app_port,ssl=self.client_tls,server_hostname='localhost');self.writers.append(writer)
        writer.write(request(target or self.target,auth));await writer.drain()
        response=await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'),1)
        return reader,writer,response
    async def asyncTearDown(self):
        for task in self.tasks:task.cancel()
        await asyncio.gather(*self.tasks,return_exceptions=True)
        for broker in self.brokers:await broker.close()
        for writer in self.writers:await close(writer)
        for server in self.servers:server.close();await server.wait_closed()
        await asyncio.sleep(.01)
    async def test_outer_tls_carrier_and_gateway_pass_200kb_unchanged(self):
        await self.start_host();reader,writer,response=await self.connect();self.assertIn(b'200',response)
        payload=b'\x16\x03\x03\x00\x05hello'+os.urandom(200000)
        writer.write(payload);await writer.drain()
        self.assertEqual(await asyncio.wait_for(reader.readexactly(len(payload)),2),payload)
        self.assertEqual(b''.join(self.received),payload)
        self.assertNotIn(HOST_SECRET.encode(),b''.join(self.received));self.assertEqual(self.connections,1)
    async def test_idle_expiration_replenishes_without_any_client_request(self):
        self.broker.idle_lease = .025
        for _ in range(6):
            host = await self.start_host()
            await asyncio.sleep(.045)
            await asyncio.gather(host, return_exceptions=True)
            self.assertEqual(self.broker.queue.qsize(), 0)
            self.assertEqual(self.broker.accepting, 0)
        self.broker.idle_lease = 2
        await self.start_host(); _,_,response = await self.connect()
        self.assertIn(b'200',response)

    async def test_stream_lifetime_reclaims_capacity_and_closes_client(self):
        self.broker.stream_lifetime = .03
        await self.start_host(); reader,writer,response = await self.connect()
        writer.write(b'\x16\x03\x03\x00\x03abc');await writer.drain()
        await reader.readexactly(8)
        self.assertEqual(await asyncio.wait_for(reader.read(),1),b'')
        await asyncio.sleep(.02)
        self.assertEqual(self.broker.accepting,0);self.assertEqual(len(self.broker.writers),0)

    async def test_nonascii_auth_is_rejected_and_capacity_recovered(self):
        reader,writer=await asyncio.open_connection('localhost',self.host_port,ssl=self.client_tls,server_hostname='localhost')
        self.writers.append(writer)
        await frame(writer,{'route':ROUTE,'secret':'é'*64})
        self.assertEqual(await read_frame(reader),{'version':1,'status':'unauthorized'})
        await close(writer);await asyncio.sleep(.02)
        self.assertEqual(self.broker.accepting,0)

    async def test_run_renews_healthy_idle_pool_without_escalating_backoff(self):
        self.broker.idle_lease = .03
        connector = self.connector(pool_size=2)
        serve_one = connector.serve_one
        renewed = asyncio.Event()
        registrations = 0

        async def observe_registration(*, on_ready):
            if registrations >= 10:
                self.broker.idle_lease = 2

            def ready():
                nonlocal registrations
                on_ready()
                registrations += 1
                if registrations >= 12:
                    renewed.set()

            await serve_one(on_ready=ready)

        connector.serve_one = observe_registration
        task = asyncio.create_task(connector.run())
        self.tasks.append(task)
        await asyncio.wait_for(renewed.wait(), 5)
        _,_,response = await self.connect()
        self.assertIn(b'200',response)

    async def test_broker_shutdown_waits_for_all_idle_handlers(self):
        await self.start_host();await self.broker.close()
        self.assertEqual(self.broker.queue.qsize(),0)
        self.assertEqual(self.broker.accepting,0)
        self.assertEqual(self.broker.writers,set());self.assertEqual(self.broker.handlers,set())

    async def test_real_nested_tls_pin_and_lost_post_reply_use_get_without_replay(self):
        ledger = {}; posts = []
        async def endpoint(reader,writer):
            self.writers.append(writer)
            try:
                header = await reader.readuntil(b'\r\n\r\n')
                method,path,_ = header.split(b'\r\n',1)[0].split(b' ')
                if method == b'POST':
                    posts.append(path);ledger[path] = 'accepted'
                    return # Deliberately lose reply after durable synthetic acceptance.
                body=json.dumps({'state':ledger.get(path)}).encode()
                writer.write(b'HTTP/1.1 200 OK\r\nContent-Length: '+str(len(body)).encode()+b'\r\n\r\n'+body)
                await writer.drain()
            finally:await close(writer)
        port=await self.listen(endpoint,tls=True);destination='127.0.0.1:'+str(port)
        self.broker.targets=frozenset({('127.0.0.1',port)});self.gateway.targets=self.broker.targets
        pin=hashlib.sha256(ssl.PEM_cert_to_DER_cert(self.cert.read_text())).hexdigest()
        async def tunnel(expected_pin):
            host=OutboundConnector('localhost',self.host_port,self.client_tls,ROUTE,HOST_SECRET,[destination])
            await self.start_host(host)
            reader,writer,response=await self.connect(target=destination);self.assertIn(b'200',response)
            await writer.start_tls(self.client_tls,server_hostname='localhost')
            actual=hashlib.sha256(writer.get_extra_info('ssl_object').getpeercert(binary_form=True)).hexdigest()
            if actual != expected_pin:
                await close(writer);raise ValueError('inner_pin_mismatch')
            return reader,writer
        with self.assertRaisesRegex(ValueError,'inner_pin_mismatch'):await tunnel('0'*64)
        self.assertEqual(posts,[])
        reader,writer=await tunnel(pin)
        writer.write(b'POST /job/synthetic-once HTTP/1.1\r\nContent-Length: 0\r\n\r\n');await writer.drain()
        self.assertEqual(await asyncio.wait_for(reader.read(),1),b'')
        reader,writer=await tunnel(pin)
        writer.write(b'GET /job/synthetic-once HTTP/1.1\r\n\r\n');await writer.drain()
        reply=await asyncio.wait_for(reader.read(),1)
        self.assertIn(b'accepted',reply);self.assertEqual(posts,[b'/job/synthetic-once']);self.assertEqual(len(ledger),1)

    async def test_wrong_app_credentials_do_not_claim_carrier(self):
        await self.start_host();_,_,response=await self.connect(auth=credentials(APP_USER,HOST_SECRET))
        self.assertIn(b'407',response);self.assertEqual(self.broker.queue.qsize(),1);self.assertEqual(self.connections,0)
    async def test_host_role_swap_and_wrong_route_rejected(self):
        for route,secret in [(ROUTE,APP_SECRET),('synthetic-route-0002',HOST_SECRET)]:
            connector=OutboundConnector('localhost',self.host_port,self.client_tls,route,secret,[self.target])
            with self.assertRaises(AuthenticationError):await connector.serve_one()
        self.assertEqual(self.broker.queue.qsize(),0);self.assertEqual(self.connections,0)
    async def test_missing_host_never_falls_back_to_local_target(self):
        _,_,response=await self.connect();self.assertIn(b'502',response);self.assertEqual(self.connections,0)
    async def test_unlisted_target_does_not_claim_carrier(self):
        await self.start_host();_,_,response=await self.connect(target='127.0.0.1:22');self.assertIn(b'403',response)
        self.assertEqual(self.broker.queue.qsize(),1);self.assertEqual(self.connections,0)
    async def test_target_failure_never_returns_200(self):
        calls=[]
        async def fail(*args):calls.append(args);raise OSError('synthetic')
        await self.start_host(self.connector(dial=fail));_,_,response=await self.connect()
        self.assertIn(b'502',response);self.assertEqual(len(calls),1)
    async def test_cancel_after_claim_retires_carrier(self):
        gate=asyncio.Event()
        async def slow(*args):await gate.wait();raise OSError('synthetic')
        await self.start_host(self.connector(dial=slow))
        task=asyncio.create_task(self.broker.dial(*self.target.split(':')[:1],int(self.target.rsplit(':',1)[1])))
        await asyncio.sleep(.02);task.cancel()
        with self.assertRaises(asyncio.CancelledError):await task
        self.assertEqual(self.broker.queue.qsize(),0)
        with self.assertRaises(asyncio.TimeoutError):await self.broker.dial('127.0.0.1',int(self.target.rsplit(':',1)[1]))
    async def test_loss_closes_stream_without_replaying_bytes(self):
        host=await self.start_host();reader,writer,response=await self.connect()
        data=b'\x16\x03\x03\x00\x03abc';writer.write(data);await writer.drain();self.assertEqual(await reader.readexactly(len(data)),data)
        host.cancel();await asyncio.gather(host,return_exceptions=True)
        self.assertEqual(await asyncio.wait_for(reader.read(),1),b'')
        await self.start_host();self.assertEqual(self.connections,1)
        self.assertEqual(b''.join(self.received),data)
    async def test_duplicate_and_oversized_frames_rejected(self):
        for data in [b'{"version":1,"version":1}\n',b'x'*1100+b'\n']:
            reader=asyncio.StreamReader();reader.feed_data(data);reader.feed_eof()
            with self.assertRaises(OSError):await read_frame(reader)
    async def test_connector_independently_rejects_unlisted_open(self):
        async def hostile(reader,writer):
            try:
                await read_frame(reader);await frame(writer,{'status':'ready'});await frame(writer,{'open':'127.0.0.1:22'})
                await reader.read()
            finally:await close(writer)
        port=await self.listen(hostile,tls=True)
        with self.assertRaises(OSError):await OutboundConnector('localhost',port,self.client_tls,ROUTE,HOST_SECRET,[self.target]).serve_one()
        self.assertEqual(self.connections,0)
    async def test_relay_certificate_failure_precedes_credentials(self):
        bad=ssl.create_default_context()
        with self.assertRaises(ssl.SSLCertVerificationError):await OutboundConnector('localhost',self.host_port,bad,ROUTE,HOST_SECRET,[self.target]).serve_one()
        self.assertEqual(self.broker.queue.qsize(),0)
    async def test_two_account_routes_same_private_address_are_isolated(self):
        other=CarrierBroker('synthetic-route-0002','c'*64,[self.target],connect_timeout=.1);self.brokers.append(other)
        port=await self.listen(other.accept_connector,tls=True)
        task=asyncio.create_task(OutboundConnector('localhost',port,self.client_tls,'synthetic-route-0002','c'*64,[self.target]).serve_one());self.tasks.append(task)
        await asyncio.sleep(.04)
        _,_,response=await self.connect();self.assertIn(b'502',response);self.assertEqual(self.connections,0)
        self.assertEqual(other.queue.qsize(),1)
    async def test_ack_and_target_bytes_can_arrive_together(self):
        async def eager(reader,writer):
            self.writers.append(writer);writer.write(b'target-first');await writer.drain();await reader.read()
        port=await self.listen(eager)
        # Broker and connector admit an exact additional synthetic target.
        destination='127.0.0.1:'+str(port);self.broker.targets=frozenset({('127.0.0.1',port)})
        connector=OutboundConnector('localhost',self.host_port,self.client_tls,ROUTE,HOST_SECRET,[destination])
        await self.start_host(connector);reader,writer=await self.broker.dial('127.0.0.1',port);self.writers.append(writer)
        self.assertEqual(await reader.readexactly(12),b'target-first')
