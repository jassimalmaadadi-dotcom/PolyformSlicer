import asyncio
from pathlib import Path
import tempfile
import unittest
from unittest.mock import AsyncMock, patch
from controller.remote_websocket_connector import WebSocketConnector, PROTOCOL_V3, run
from controller.remote_access import credentials
from controller.companion_identity import identity
class ConnectorTests(unittest.IsolatedAsyncioTestCase):
    def make(self,path='/studio/v3/host'):
        return WebSocketConnector('wss://relay.example'+path,credentials('synthetic-host-001','b'*64).decode(),1234)
    async def test_v3_never_offers_legacy(self):
        c=self.make();c._serve=AsyncMock(side_effect=OSError('refused'))
        with self.assertRaises(OSError):await c.serve_one()
        self.assertEqual(c._serve.await_args.args[1],[PROTOCOL_V3]);self.assertEqual(c._serve.await_count,1)
    async def test_legacy_class_remains_explicitly_separate(self):
        c=self.make('/studio/v1/host');c._serve=AsyncMock(return_value=True)
        self.assertTrue(await c.serve_one());self.assertEqual(c._serve.await_args.args[1],['studio-stream-v2','studio-stream-v1'])
    async def refused(self,endpoint,gateway,host):
        with patch('controller.remote_websocket_connector.load_config',side_effect=[gateway,gateway,host]),patch('controller.remote_websocket_connector.read_file',return_value=endpoint),patch('asyncio.start_server',new_callable=AsyncMock) as listener:
            with self.assertRaises(ValueError) as caught:await run(Path('/synthetic/gateway.json'),Path('/synthetic/host.json'))
            listener.assert_not_called()
        return str(caught.exception)
    async def test_unknown_endpoint_refuses_before_listener(self):
        from controller.remote_access import Gateway
        g=Gateway('synthetic-mac-0001','a'*64,['127.0.0.1:9443']);h=Gateway('synthetic-host-001','b'*64,['127.0.0.1:1'])
        for path in ('/studio/v2/host','/studio/v4/host','/'):
            with self.subTest(path=path):self.assertEqual(await self.refused(b'wss://relay.example'+path.encode(),g,h),'remote_pairing_upgrade_required')
    async def test_v3_with_shared_credentials_refuses_before_listener(self):
        from controller.remote_access import Gateway
        shared=Gateway('synthetic-mac-0001','a'*64,['127.0.0.1:9443'])
        self.assertEqual(await self.refused(b'wss://relay.example/studio/v3/host',shared,Gateway('synthetic-mac-0001','a'*64,['127.0.0.1:1'])),'independent_gateway_host_credentials_required')
    async def test_original_pairing_keeps_its_plain_local_gateway_during_transition(self):
        # The old route is served as before (test_remote_direct covers it end to end);
        # it never opens the v3 TLS entry or reads its certificate.
        from controller.remote_access import Gateway
        g=Gateway('synthetic-mac-0001','a'*64,['127.0.0.1:9443']);h=Gateway('synthetic-host-001','b'*64,['127.0.0.1:1'])
        seen=[]
        async def relay(client):seen.append((client.secure_v3,client.gateway_port))
        def read(path,**kw):
            self.assertEqual(Path(path).name,'host.endpoint');return b'wss://relay.example/studio/v1/host'
        with patch('controller.remote_websocket_connector.load_config',side_effect=[g,g,h]),patch('controller.remote_websocket_connector.read_file',side_effect=read),\
             patch('controller.remote_websocket_connector.start_direct',new=AsyncMock(return_value=None)),patch('controller.remote_websocket_connector.MacGatewayV3') as envelope,\
             patch.object(WebSocketConnector,'run',relay):
            await run(Path('/synthetic/gateway.json'),Path('/synthetic/host.json'))
        envelope.assert_not_called();self.assertEqual(len(seen),1);self.assertFalse(seen[0][0]);self.assertGreater(seen[0][1],0)
    def test_development_identity_does_not_claim_release(self):
        value=identity(Path('/definitely-not-present-companion-build.json'));self.assertEqual(value['version'],'development');self.assertEqual(value['remote_protocol'],3)
if __name__=='__main__':unittest.main()
