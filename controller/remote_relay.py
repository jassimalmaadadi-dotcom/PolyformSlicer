"""Outbound, one-use TLS carriers for Studio's existing CONNECT gateway.

Application TLS, pins, authentication and job semantics remain end-to-end.
No stream or application request is ever queued for replay after a disconnect.
Importing this module installs nothing and opens no network listener.
"""
import argparse
import asyncio
import contextlib
import hmac
import json
import re
import ssl

from .remote_access import Gateway, target, credentials

MAX_FRAME = 1024


class AuthenticationError(OSError):
    pass


def identifier(value):
    if not isinstance(value, str) or not re.fullmatch(r'[a-z0-9-]{16,64}', value):
        raise ValueError('invalid_route')
    return value


def secret(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9a-f]{64}', value):
        raise ValueError('invalid_secret')
    return value


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError('duplicate_field')
        obj[key] = value
    return obj


async def read_frame(reader, timeout=5):
    try:
        line = await asyncio.wait_for(reader.readuntil(b'\n'), timeout)
        if len(line) > MAX_FRAME:
            raise ValueError('frame_too_large')
        value = json.loads(line, object_pairs_hook=unique_object)
        if not isinstance(value, dict) or type(value.get('version')) is not int or value['version'] != 1:
            raise ValueError('invalid_frame')
        return value
    except (ValueError, UnicodeError, asyncio.IncompleteReadError, asyncio.LimitOverrunError) as error:
        raise OSError('invalid_carrier_frame') from error


async def frame(writer, value, timeout=5):
    data = json.dumps({'version': 1, **value}, separators=(',', ':')).encode() + b'\n'
    if len(data) > MAX_FRAME:
        raise ValueError('frame_too_large')
    writer.write(data)
    await asyncio.wait_for(writer.drain(), timeout)


async def close(writer):
    writer.close()
    with contextlib.suppress(Exception):
        await asyncio.wait_for(asyncio.shield(writer.wait_closed()), 2)


class CarrierBroker:
    """One account's route. Pass dial to only that account's Gateway instance."""
    def __init__(self, route_id, host_secret, allowed_targets, *, max_carriers=4,
                 idle_lease=30, connect_timeout=4, stream_lifetime=1800):
        self.route_id = identifier(route_id)
        self.host_secret = secret(host_secret)
        self.targets = frozenset(target(x) for x in allowed_targets)
        if not 1 <= len(self.targets) <= 2 or not 1 <= max_carriers <= 16:
            raise ValueError('invalid_carrier_configuration')
        self.queue = asyncio.Queue(maxsize=max_carriers)
        self.max_carriers = max_carriers
        self.idle_lease, self.connect_timeout, self.stream_lifetime = idle_lease, connect_timeout, stream_lifetime
        self.writers = set()
        self.handlers = set()
        self.accepting = 0
        self.closed = False

    def _prune_idle(self):
        # No await: all queue changes are atomic on the broker event loop.
        alive = []
        while not self.queue.empty():
            item = self.queue.get_nowait()
            if not item[1].is_closing() and not item[0].at_eof(): alive.append(item)
        for item in alive: self.queue.put_nowait(item)

    async def accept_connector(self, reader, writer):
        admitted = False
        handler = asyncio.current_task(); self.handlers.add(handler)
        try:
            if self.closed or self.accepting >= self.max_carriers:
                return
            self.accepting += 1; admitted = True; self.writers.add(writer)
            hello = await read_frame(reader)
            if (set(hello) != {'version', 'route', 'secret'} or
                    not isinstance(hello['route'], str) or not hello['route'].isascii() or
                    not isinstance(hello['secret'], str) or not hello['secret'].isascii() or
                    not hmac.compare_digest(hello['route'], self.route_id) or
                    not hmac.compare_digest(hello['secret'], self.host_secret)):
                await frame(writer, {'status': 'unauthorized'})
                return
            self._prune_idle()
            await frame(writer, {'status': 'ready'})
            claimed = asyncio.Event()
            item = (reader, writer, claimed)
            self.queue.put_nowait(item)
            try:
                await asyncio.wait_for(claimed.wait(), self.idle_lease)
            except asyncio.TimeoutError:
                return
            # The consumer owns reads after registration; never race its ACK.
            await asyncio.wait_for(asyncio.shield(writer.wait_closed()), self.stream_lifetime)
        except (OSError, asyncio.TimeoutError, asyncio.QueueFull):
            pass
        finally:
            await close(writer)
            self.writers.discard(writer)
            self._prune_idle()
            if admitted: self.accepting -= 1
            self.handlers.discard(handler)

    async def dial(self, host, port):
        if self.closed or (host, port) not in self.targets:
            raise OSError('carrier_target_rejected')
        writer = None
        try:
            async def claim():
                while True:
                    reader, candidate, claimed = await self.queue.get()
                    if candidate.is_closing() or reader.at_eof():
                        continue
                    claimed.set()
                    return reader, candidate
            reader, writer = await asyncio.wait_for(claim(), self.connect_timeout)
            await frame(writer, {'open': host + ':' + str(port)}, self.connect_timeout)
            ack = await read_frame(reader, self.connect_timeout)
            if ack != {'version': 1, 'status': 'connected'}:
                raise OSError('carrier_target_unavailable')
            return reader, writer
        except BaseException:
            # Cancellation after consuming a carrier retires it permanently.
            if writer is not None: await close(writer)
            raise

    async def close(self):
        self.closed = True
        tasks = [task for task in self.handlers if task is not asyncio.current_task()]
        for task in tasks: task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await asyncio.gather(*(close(w) for w in list(self.writers)))
        self._prune_idle()


class OutboundConnector:
    """Mac-originated TLS only; no inbound home port and no Bambu credentials."""
    def __init__(self, relay_host, relay_port, tls_context, route_id, host_secret, allowed_targets,
                 *, pool_size=2, idle_timeout=90, lease_timeout=40, dial=asyncio.open_connection):
        if tls_context is None or tls_context.verify_mode != ssl.CERT_REQUIRED or not tls_context.check_hostname:
            raise ValueError('verified_relay_tls_required')
        if not isinstance(relay_host, str) or not relay_host or not 1 <= relay_port <= 65535 or not 1 <= pool_size <= 4:
            raise ValueError('invalid_connector_configuration')
        self.host, self.port, self.tls = relay_host, relay_port, tls_context
        self.route_id, self.host_secret = identifier(route_id), secret(host_secret)
        self.targets = frozenset(target(x) for x in allowed_targets)
        if not 1 <= len(self.targets) <= 2: raise ValueError('invalid_targets')
        self.pool_size, self.idle_timeout, self.lease_timeout = pool_size, idle_timeout, lease_timeout
        self.dial = dial

    async def serve_one(self, *, on_ready=None):
        upstream = None; carrier = None; tasks = []
        try:
            reader, carrier = await asyncio.wait_for(asyncio.open_connection(
                self.host, self.port, ssl=self.tls, server_hostname=self.host, limit=MAX_FRAME + 1), 5)
            await frame(carrier, {'route': self.route_id, 'secret': self.host_secret})
            ready = await read_frame(reader)
            if ready == {'version': 1, 'status': 'unauthorized'}:
                raise AuthenticationError('carrier_authentication_rejected')
            if ready != {'version': 1, 'status': 'ready'}:
                raise OSError('carrier_not_ready')
            if on_ready is not None: on_ready()
            directive = await read_frame(reader, self.lease_timeout)
            if set(directive) != {'version', 'open'} or target(directive['open']) not in self.targets:
                raise OSError('carrier_target_rejected')
            host, port = target(directive['open'])
            target_reader, upstream = await asyncio.wait_for(self.dial(host, port), 3)
            await frame(carrier, {'status': 'connected'})
            async def pump(source, destination):
                while True:
                    data = await asyncio.wait_for(source.read(65536), self.idle_timeout)
                    if not data: return
                    destination.write(data)
                    await asyncio.wait_for(destination.drain(), self.idle_timeout)
            tasks = [asyncio.create_task(pump(reader, upstream)), asyncio.create_task(pump(target_reader, carrier))]
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done: task.result()
        finally:
            for task in tasks: task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            if upstream is not None: await close(upstream)
            if carrier is not None: await close(carrier)

    async def run(self):
        async def slot():
            delay = .25
            while True:
                def healthy():
                    nonlocal delay
                    delay = .25
                try:
                    await self.serve_one(on_ready=healthy)
                    delay = .25
                except (AuthenticationError, ssl.SSLCertVerificationError):
                    raise # Permanent configuration/trust failure; no hot loop.
                except (OSError, asyncio.TimeoutError, ValueError):
                    pass
                await asyncio.sleep(delay)
                delay = min(delay * 2, 15)
        tasks = [asyncio.create_task(slot()) for _ in range(self.pool_size)]
        try:
            await asyncio.gather(*tasks)
        finally:
            for task in tasks: task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


def private_config(path):
    from . import lifecycle
    value = json.loads(lifecycle.read_file(path, private=True), object_pairs_hook=unique_object)
    if not isinstance(value, dict): raise ValueError('invalid_configuration')
    return value


async def main_async(mode, config):
    common = {'route_id','host_secret','targets'}
    if mode == 'connector':
        if set(config) != common | {'relay_host','relay_port','relay_ca'}: raise ValueError('invalid_configuration')
        tls = ssl.create_default_context(cafile=config['relay_ca'])
        await OutboundConnector(config['relay_host'],config['relay_port'],tls,config['route_id'],config['host_secret'],config['targets']).run()
    else:
        if set(config) != common | {'app_user','app_secret','certificate','key','app_port','host_port'}: raise ValueError('invalid_configuration')
        if config['host_secret'] == config['app_secret']: raise ValueError('separate_credentials_required')
        credentials(config['app_user'],config['app_secret'])
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);tls.minimum_version = ssl.TLSVersion.TLSv1_2
        tls.load_cert_chain(config['certificate'],config['key'])
        broker = CarrierBroker(config['route_id'],config['host_secret'],config['targets'])
        gateway = Gateway(config['app_user'],config['app_secret'],config['targets'],dial=broker.dial)
        # Deliberately loopback-only. Public hosting and certificate provisioning
        # are a separate deployment decision, not an accidental CLI default.
        host = await asyncio.start_server(broker.accept_connector,'127.0.0.1',config['host_port'],ssl=tls,limit=MAX_FRAME+1)
        try:
            async with host:
                app = await asyncio.start_server(gateway.handle,'127.0.0.1',config['app_port'],ssl=tls,limit=8193)
                async with app: await asyncio.gather(host.serve_forever(),app.serve_forever())
        finally: await broker.close()


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode',choices=['relay','connector']);parser.add_argument('--config',required=True)
    args=parser.parse_args()
    asyncio.run(main_async(args.mode,private_config(args.config)))


if __name__ == '__main__': main()
