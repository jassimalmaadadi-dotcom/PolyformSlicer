"""Further printers: more home-network destinations for the paired pipe, nothing else."""
import asyncio
import json
import os
from pathlib import Path
import tempfile
import unittest

from controller import further_printers as further
from controller.remote_access import Gateway, credentials, parse_connect

USER = 'synthetic-client-0001'
SECRET = 'a' * 64
AUTH = credentials(USER, SECRET)
FIRST = ['127.0.0.1:9443', '192.168.1.20:8883', '192.168.1.20:322']


def request(destination):
    return (b'CONNECT ' + destination.encode() + b' HTTP/1.1\r\nHost: ' + destination.encode() +
            b'\r\nProxy-Authorization: ' + AUTH + b'\r\n\r\n')


class FurtherPrinterListTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(); self.addCleanup(self.directory.cleanup)
        self.private = Path(self.directory.name)/'private'; self.private.mkdir(mode=0o700)
        self.path = self.private/further.NAME

    def test_only_home_network_addresses_in_canonical_form(self):
        self.assertEqual(further.hosts(['192.168.1.21', '10.0.0.7', '172.16.5.9']), ['192.168.1.21', '10.0.0.7', '172.16.5.9'])
        for bad in ['127.0.0.1', '8.8.8.8', '192.168.1.021', '192.168.1', '192.168.1.21:8883', 'printer.local', '169.254.1.1',
                    '172.32.0.1', '::1', '', ' 192.168.1.21', 19216811, None]:
            with self.subTest(address=bad):
                with self.assertRaises(ValueError): further.hosts([bad])
        with self.assertRaises(ValueError): further.hosts(['192.168.1.21', '192.168.1.21'])
        with self.assertRaises(ValueError): further.hosts(['192.168.1.' + str(n) for n in range(2, 2 + further.MAX_PRINTERS + 1)])
        with self.assertRaises(ValueError): further.hosts('192.168.1.21')

    def test_each_address_opens_the_status_and_camera_ports_only(self):
        self.assertEqual(further.targets(['192.168.1.21']), frozenset({('192.168.1.21', 8883), ('192.168.1.21', 322)}))
        self.assertEqual(further.targets([]), frozenset())

    def test_list_is_saved_privately_and_replaced_whole(self):
        self.assertEqual(further.read(self.path), [])
        self.assertEqual(further.write(self.path, ['192.168.1.21']), ['192.168.1.21'])
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(self.path.read_bytes()), {'schema_version': 1, 'hosts': ['192.168.1.21']})
        self.assertEqual(further.write(self.path, ['10.0.0.7', '192.168.1.22']), ['10.0.0.7', '192.168.1.22'])
        self.assertEqual(further.read(self.path), ['10.0.0.7', '192.168.1.22'])
        with self.assertRaises(ValueError): further.write(self.path, ['8.8.8.8'])
        self.assertEqual(further.read(self.path), ['10.0.0.7', '192.168.1.22'], 'A refused list changes nothing')
        self.assertEqual(further.write(self.path, []), [])
        self.assertEqual([p.name for p in self.private.iterdir()], [further.NAME], 'No temporary file is left behind')

    def test_a_file_that_is_not_private_or_not_exact_is_refused(self):
        for raw in [b'{"schema_version":2,"hosts":[]}', b'{"schema_version":1,"hosts":["8.8.8.8"]}', b'[]',
                    b'{"schema_version":1,"hosts":[],"targets":["10.0.0.1:22"]}', b'{"schema_version":true,"hosts":[]}', b'not json']:
            with self.subTest(raw=raw):
                self.path.write_bytes(raw); os.chmod(self.path, 0o600)
                with self.assertRaises(ValueError): further.read(self.path)
                self.assertEqual(further.Destinations(self.path)(), frozenset())
        self.path.write_bytes(b'{"schema_version":1,"hosts":["192.168.1.21"]}'); os.chmod(self.path, 0o644)
        with self.assertRaises(ValueError): further.read(self.path)
        self.assertEqual(further.Destinations(self.path)(), frozenset())
        os.unlink(self.path); os.symlink(self.private/'elsewhere', self.path)
        with self.assertRaises(OSError): further.read(self.path)
        self.assertEqual(further.Destinations(self.path)(), frozenset())

    def test_destinations_follow_the_file_without_a_restart(self):
        destinations = further.Destinations(self.path)
        self.assertEqual(destinations(), frozenset())
        further.write(self.path, ['192.168.1.21'])
        self.assertEqual(destinations(), further.targets(['192.168.1.21']))
        further.write(self.path, ['192.168.1.22'])
        self.assertEqual(destinations(), further.targets(['192.168.1.22']))
        os.unlink(self.path)
        self.assertEqual(destinations(), frozenset())


class GatewayFurtherPrinterTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(); self.addCleanup(self.directory.cleanup)
        self.private = Path(self.directory.name)/'private'; self.private.mkdir(mode=0o700)
        self.path = self.private/further.NAME

    def connect(self, gateway, destination):
        """Runs one CONNECT through the gateway's own handler; returns the status and what was dialed."""
        dialed = []
        async def dial(host, port):
            dialed.append((host, port)); raise OSError('synthetic: nothing listens')
        gateway.dial = dial
        async def run():
            reader = asyncio.StreamReader(); reader.feed_data(request(destination)); reader.feed_eof()
            class Writer:
                def __init__(self): self.data = b''
                def write(self, data): self.data += data
                async def drain(self): pass
                def close(self): pass
                async def wait_closed(self): pass
            writer = Writer()
            await gateway.handle(reader, writer)
            return int(writer.data.split(b' ')[1])
        return asyncio.run(run()), dialed

    def test_a_registered_printer_is_dialed_and_nothing_else_is(self):
        gateway = Gateway(USER, SECRET, FIRST)
        self.assertEqual(self.connect(gateway, '192.168.1.21:8883'), (403, []), 'Unknown until the iPad registers it')
        gateway.further = further.Destinations(self.path)
        self.assertEqual(self.connect(gateway, '192.168.1.21:8883'), (403, []))
        further.write(self.path, ['192.168.1.21'])
        # 502: the gateway dialed it (nothing listens in this test).
        self.assertEqual(self.connect(gateway, '192.168.1.21:8883'), (502, [('192.168.1.21', 8883)]))
        self.assertEqual(self.connect(gateway, '192.168.1.21:322'), (502, [('192.168.1.21', 322)]))
        for other in ['192.168.1.21:22', '192.168.1.21:990', '192.168.1.21:9443', '192.168.1.22:8883', '8.8.8.8:8883']:
            with self.subTest(destination=other): self.assertEqual(self.connect(gateway, other), (403, []))
        # The first printer's destinations never depend on the list.
        self.assertEqual(self.connect(gateway, '192.168.1.20:8883'), (502, [('192.168.1.20', 8883)]))
        further.write(self.path, [])
        self.assertEqual(self.connect(gateway, '192.168.1.21:8883'), (403, []))
        self.assertEqual(self.connect(gateway, '192.168.1.20:8883'), (502, [('192.168.1.20', 8883)]))

    def test_authentication_still_precedes_any_destination(self):
        further.write(self.path, ['192.168.1.21'])
        allowed = Gateway(USER, SECRET, FIRST).targets | further.Destinations(self.path)()
        wrong = (b'CONNECT 192.168.1.21:8883 HTTP/1.1\r\nHost: 192.168.1.21:8883\r\nProxy-Authorization: ' +
                 credentials(USER, 'b' * 64) + b'\r\n\r\n')
        self.assertEqual(parse_connect(wrong, AUTH, allowed), (407, None))
        self.assertEqual(parse_connect(request('192.168.1.21:8883'), AUTH, allowed), (200, ('192.168.1.21', 8883)))


if __name__ == '__main__': unittest.main()
