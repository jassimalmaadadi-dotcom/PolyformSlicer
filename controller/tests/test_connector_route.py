"""Per-route hosts (sr3h-) retry slowly on refusals and report a gone route (§4.7). Offline fakes only."""
import asyncio
import base64
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from websockets.datastructures import Headers
from websockets.exceptions import InvalidStatus
from websockets.http11 import Response
from controller import remote_websocket_connector as c
from controller.remote_access import credentials

ROUTE = 'abcdefghijklmnopqrstuvwxyz'


def refused(status):
    return InvalidStatus(Response(status, 'refused', Headers()))


class Stop(Exception): pass


class RouteConnectorTests(unittest.IsolatedAsyncioTestCase):
    def make(self, user, health=None):
        return c.WebSocketConnector('wss://relay.example/studio/v3/host', credentials(user, 'b'*64).decode(), 1234,
                                    pool_size=1, health_path=health)

    async def drive(self, connector, statuses, limit=3):
        """Answer each carrier attempt with the next status; record the waits."""
        waits = []
        answers = iter(statuses)
        async def serve(on_ready=lambda: None):
            raise refused(next(answers))
        real_sleep = asyncio.sleep
        async def sleep(delay):
            if delay == 5: await real_sleep(0); return  # the health heartbeat, not a carrier wait
            waits.append(delay)
            if len([w for w in waits if w >= 1]) >= limit: raise Stop()
        connector.serve_one = serve
        with patch('controller.remote_websocket_connector.asyncio.sleep', new=sleep):
            with self.assertRaises(Stop): await connector.run()
        return [w for w in waits if w >= 1]

    def test_only_sr3h_usernames_are_route_hosts(self):
        self.assertTrue(c.route_host_of(credentials('sr3h-' + ROUTE, 'b'*64).decode()))
        for user in ('sr3a-' + ROUTE, 'studio-host-' + 'c'*24, 'sr3h-' + ROUTE[:-1], 'sr3h-' + ROUTE + 'a', 'sr3h-' + ROUTE.upper(), 'sr3h-' + ROUTE[:-1] + '1'):
            raw = 'Basic ' + base64.b64encode((user + ':' + 'b'*64).encode()).decode()
            self.assertFalse(c.route_host_of(raw), user)
        self.assertFalse(c.route_host_of('Basic %%%'))

    async def test_route_host_401_is_a_slow_retry_not_an_exit(self):
        connector = self.make('sr3h-' + ROUTE)
        self.assertEqual(await self.drive(connector, [401, 403, 401]), [900, 3600, 3600])
        self.assertFalse(connector.route_gone)

    async def test_owner_401_stays_terminal(self):
        connector = self.make('studio-host-' + 'c'*24)
        async def serve(on_ready=lambda: None): raise refused(401)
        connector.serve_one = serve
        with self.assertRaises(c.TerminalConnectorError): await connector.run()

    async def test_410_marks_the_route_gone_in_the_health_file(self):
        with tempfile.TemporaryDirectory() as directory:
            health = Path(directory).resolve()/'connector-health.json'
            connector = self.make('sr3h-' + ROUTE, health)
            self.assertEqual(await self.drive(connector, [410, 410, 410], limit=2), [900, 3600])
            self.assertTrue(connector.route_gone)
            value = json.loads(health.read_bytes())
            self.assertIs(value['route_gone'], True); self.assertIs(value['ready'], False)
            self.assertNotIn('streams', value)

    async def test_owner_410_keeps_the_old_short_backoff(self):
        connector = self.make('studio-host-' + 'c'*24)
        self.assertEqual(await self.drive(connector, [410, 410, 410]), [2, 4, 8])
        self.assertFalse(connector.route_gone)


if __name__ == '__main__': unittest.main()
