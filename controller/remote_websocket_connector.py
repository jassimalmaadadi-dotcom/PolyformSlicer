"""Mac-originated WSS carriers for the single-owner Cloudflare prototype.

The local Gateway authenticates each CONNECT and permits only paired targets.
A disconnected carrier is retired, never resumed. The pool only replaces empty
connections. No printer credentials or controller API bearer leave inner TLS.
"""
import argparse
import asyncio
import base64
import contextlib
import os
import re
import ssl
import time
from pathlib import Path
from urllib.parse import urlsplit
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus
from .remote_access import CHUNK, MAX_HEADER, load_config
from . import further_printers
from .remote_websocket import PROTOCOL
from .websocket_flow import pump
from .diagnostic_log import report
from .companion_identity import identity as companion_identity
from .remote_gateway_tls import MacGatewayV3, StreamPair, server_context

PROTOCOL_V2 = 'studio-stream-v2'
PROTOCOL_V3 = 'studio-stream-auth-v3'
# The relay names the paired stream's window in its greeting. An old relay only
# sends 'paired' (one outstanding frame per direction).
GREETINGS = {'paired': 1, 'paired-v2': 8}
# At most one window of data frames plus one window of ACKs (16 frames for v2)
# is ever in flight towards this carrier. The receive queue holds twice that,
# so a conforming relay never makes it pause reading (a paused socket cannot
# read keepalive pongs either; v1's queue of 2 was only ever enough for v1).
# Memory stays bounded at RECEIVE_QUEUE x max_size (2 MiB per carrier).
RECEIVE_QUEUE = 4 * max(GREETINGS.values())
# After a relay refuses the v2 offer, carriers offer exactly v1 for this long
# and then try v2 again, so a relay upgraded (or rolled back) while this
# connector runs is picked up without a restart. On an old relay this costs at
# most one refused handshake per carrier per interval.
V2_RETRY_AFTER = 300
# A per-route host (enrolled by itself, username sr3h-<route>) never stops for
# good on a refusal: after a relay rollback the route answers 401 until the
# relay is forward again, and a route the relay no longer has answers 410 until
# the next pairing moves the Mac to a new one (§4.7). It retries slowly instead:
# 15 minutes, then every 60 minutes. The owner's env route keeps the terminal rule.
ROUTE_HOST = re.compile(r'sr3h-[a-z2-7]{26}')
ROUTE_RETRY = (15 * 60, 60 * 60)


def route_host_of(authorization):
    """Whether a Basic host credential belongs to a per-route host (sr3h-)."""
    try:
        user = base64.b64decode(authorization.split(' ', 1)[1], validate=True).decode('ascii').split(':', 1)[0]
    except (ValueError, IndexError, UnicodeDecodeError):
        return False
    return ROUTE_HOST.fullmatch(user) is not None



class ExactEndpointConnect(connect):
    def process_redirect(self, exc):
        return exc


class TerminalConnectorError(OSError):
    pass


class WebSocketConnector:
    def __init__(self, url, host_authorization, gateway_port, *, tls=None, pool_size=4, health_path=None, mobile_connections=None):
        self.mobile_connections = mobile_connections
        parsed = urlsplit(url)
        if (parsed.scheme != 'wss' or not parsed.hostname or parsed.username or parsed.password or
                parsed.query or parsed.fragment or parsed.path not in ('/studio/v1/host', '/studio/v3/host') or parsed.port not in (None, 443)):
            raise ValueError('invalid_relay_url')
        if not isinstance(host_authorization, str) or not host_authorization.startswith('Basic ') or not host_authorization.isascii():
            raise ValueError('invalid_host_authorization')
        self.url, self.authorization, self.gateway_port = url, host_authorization, gateway_port
        self.secure_v3 = parsed.path == "/studio/v3/host"
        self.tls = tls or ssl.create_default_context()
        if self.tls.verify_mode != ssl.CERT_REQUIRED or not self.tls.check_hostname:
            raise ValueError('verified_relay_tls_required')
        self.pool_size = pool_size
        self.ready_carriers = 0
        self.active_streams = 0
        self.health_path = health_path
        self.route_host = route_host_of(host_authorization)
        # Set when the relay said this route no longer exists (410); the window
        # then asks for a new pairing, which moves the Mac to a new route.
        self.route_gone = False
        if not 1 <= pool_size <= 4: raise ValueError('invalid_pool_size')
        # Monotonic time until which carriers offer exactly v1 (V2_RETRY_AFTER).
        self.v1_only_until = 0.0
        # Last stream window written to the service log.
        self.reported_window = None

    @property
    def offer_v2(self):
        return time.monotonic() >= self.v1_only_until

    async def serve_one(self, on_ready=lambda: None) -> bool:
        if self.secure_v3:
            # No retry with legacy after any v3 authentication/protocol failure.
            return await self._serve(on_ready, [PROTOCOL_V3])
        if self.offer_v2:
            try:
                return await self._serve(on_ready, [PROTOCOL_V2, PROTOCOL])
            except InvalidStatus as error:
                # A relay that predates v2 refuses any other offer with 403.
                # Retry this attempt once with exactly v1, and stay on v1 for
                # V2_RETRY_AFTER seconds before offering v2 again.
                if error.response.status_code != 403: raise
                self.v1_only_until = time.monotonic() + V2_RETRY_AFTER
        return await self._serve(on_ready, [PROTOCOL])

    async def _serve(self, on_ready, subprotocols) -> bool:
        # proxy=None also prevents unintended environment proxy forwarding.
        async with ExactEndpointConnect(self.url, additional_headers={'Authorization': self.authorization},
                           subprotocols=subprotocols, ssl=self.tls, proxy=None,
                           compression=None, max_size=CHUNK, max_queue=RECEIVE_QUEUE, write_limit=CHUNK,
                           open_timeout=10, close_timeout=1, ping_interval=20, ping_timeout=20) as ws:
            if ws.subprotocol not in subprotocols: raise TerminalConnectorError('invalid_protocol')
            self.ready_carriers += 1
            self.route_gone = False
            try:
                on_ready()
                # An unused host socket expires; it never holds a queued app command.
                try:
                    greeting = await asyncio.wait_for(ws.recv(), 600)
                except asyncio.TimeoutError:
                    return False  # Idle lease renewal did not serve a stream.
                window = (8 if greeting == 'paired-auth-v3' else None) if self.secure_v3 else (GREETINGS.get(greeting) if isinstance(greeting, str) else None)
                # A socket accepted as v1 can never carry a v2 stream.
                if window is None or (window > 1 and ws.subprotocol != (PROTOCOL_V3 if self.secure_v3 else PROTOCOL_V2)):
                    raise TerminalConnectorError('invalid_pairing')
                if window != self.reported_window:
                    # Once per change, so a relay deploy can be confirmed from the
                    # service log: relay_stream_window=8 means v2 is in use.
                    self.reported_window = window
                    report('relay_stream_window=' + str(window))
                reader, writer = await asyncio.wait_for(asyncio.open_connection('127.0.0.1', self.gateway_port), 5)
                self.active_streams += 1
                try:
                    await pump(ws, reader, writer, window=window)
                finally:
                    self.active_streams -= 1
                    writer.close()
                    with contextlib.suppress(OSError, asyncio.TimeoutError): await asyncio.wait_for(writer.wait_closed(), 1)
                return True  # The paired stream completed, even if it was very short.
            finally:
                self.ready_carriers -= 1

    async def run(self):
        async def slot(index):
            await asyncio.sleep(index * .2)
            delay = 1
            def ready():
                nonlocal delay
                delay = 1
            while True:
                try:
                    # A served stream re-arms the slot at once: every relayed
                    # request needs a fresh carrier, and the relay waits only
                    # briefly for one. Failures and empty returns back off.
                    served = await self.serve_one(ready); delay = 1
                    if served: continue
                    # Empty returns retain backoff; elapsed time is not evidence
                    # that a carrier served a request.
                except InvalidStatus as error:
                    status = error.response.status_code
                    if self.route_host and status in (401, 403, 410):
                        if status == 410 and not self.route_gone:
                            self.route_gone = True; write_health(self.ready_carriers > 0)
                        delay = ROUTE_RETRY[0] if delay < ROUTE_RETRY[0] else ROUTE_RETRY[1]
                        await asyncio.sleep(delay); continue
                    # Terminal authorization failures must not become a retry storm.
                    if status in (301, 302, 303, 307, 308, 401, 403):
                        raise TerminalConnectorError('relay_rejected') from None
                    delay = min(delay * 2, 30)
                except (ssl.SSLCertVerificationError, TerminalConnectorError):
                    raise
                except (OSError, asyncio.TimeoutError, ConnectionClosed, ValueError):
                    delay = min(delay * 2, 30)
                await asyncio.sleep(delay)
        def write_health(ready, *, stopped=False):
            if self.health_path is not None:
                from .companion_update import atomic, canonical
                value = {'build_id':companion_identity()['build_id'], 'ready':ready, 'pid':os.getpid(), 'updated':time.time()}
                # Present only when they say something: a stream in use (the night
                # update waits), or a route the relay no longer has (the window asks to pair).
                if self.active_streams > 0: value['streams'] = self.active_streams
                if self.route_gone: value['route_gone'] = True
                if self.mobile_connections is not None and not stopped:
                    value['mobile_connections'] = self.mobile_connections.snapshot()
                    scope = getattr(self.mobile_connections, 'pairing_scope', None)
                    if scope is not None:
                        value['pairing_scope'] = scope
                atomic(self.health_path, canonical(value))
        async def heartbeat():
            while True:
                write_health(self.ready_carriers > 0)
                await asyncio.sleep(5)
        tasks = [asyncio.create_task(slot(index)) for index in range(self.pool_size)]
        # The heartbeat only refreshes the health file; without one it has nothing to do.
        if self.health_path is not None: tasks.append(asyncio.create_task(heartbeat()))
        try: await asyncio.gather(*tasks)
        finally:
            for task in tasks: task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            write_health(False, stopped=True)


DIRECT_OFF_FILE = 'direct.disabled'


def direct_disabled(private):
    # Kill switch: a file beside the host config, or STUDIO_DIRECT_LINK=0. The
    # gateway then answers 403 to signaling and every iPad stays on the relay.
    return os.environ.get('STUDIO_DIRECT_LINK', '').strip() == '0' or os.path.lexists(Path(private) / DIRECT_OFF_FILE)


async def start_direct(private, gateway_port):
    # The direct link is optional: any failure leaves the relay path unchanged.
    if direct_disabled(private):
        report('direct_disabled')
        return None
    try:
        from .remote_direct import DirectServer
        return await DirectServer.start(private, gateway_port)
    except Exception as error:
        # Keep the useful failure category; never print exception text or
        # arbitrary class names, which could contain paths or private values.
        reason = ('ModuleNotFoundError' if isinstance(error, ModuleNotFoundError)
                  else 'OSError' if isinstance(error, OSError) else 'other')
        report('direct_unavailable reason=' + reason)
        return None


def read_file(path, **options):
    # Only the macOS CLI file-based setup needs POSIX lifecycle access. The
    # carrier itself also runs with configuration supplied by other hosts.
    from .lifecycle import read_file as read_lifecycle_file
    return read_lifecycle_file(path, **options)


def guarded_tunnel(private, handler):
    # File-based Mac host only. Camera, MQTT and direct tunnels can bypass HTTP.
    from .fresh_transaction import update_activity

    async def guarded(reader, writer):
        with contextlib.ExitStack() as stack:
            try:
                stack.enter_context(update_activity(private))
            except (OSError, ValueError):
                writer.close()
                return
            await handler(reader, writer)
    return guarded


async def run(gateway_config, host_config):
    # Reuse the strict owner-only, no-follow, bounded config loader for secrets.
    try:
        gateway = load_config(gateway_config)
        # Direct tunnels get their own Gateway from the same config (same
        # authentication and targets) with its own admission budget and
        # connection cap, so direct peers can never starve the relay carriers.
        direct_gateway = load_config(gateway_config)
        host = load_config(host_config)
        endpoint = read_file(host_config.with_suffix('.endpoint'), maximum=2048).decode('ascii').strip()
    except OSError:
        raise ValueError('remote_configuration_unavailable') from None
    async def dial(host, port):
        try:
            return await asyncio.open_connection(host, port)
        except OSError as error:
            # Protected service log: reason only, never endpoint or credentials.
            report('remote_target_unreachable' + ((' errno=' + str(error.errno)) if type(error.errno) is int and error.errno >= 0 else ''))
            raise
    from .server.service import MobileConnections
    store = further_printers.FileStore(Path(gateway_config).parent / further_printers.NAME, gateway.direct_key)
    presence = MobileConnections(time.monotonic, store.confirm_tunnel_device)
    presence.pairing_scope = store.scope
    gateway.mobile_connections = direct_gateway.mobile_connections = presence
    gateway.dial = direct_gateway.dial = dial
    # Further printers registered by the paired iPad: more home-network destinations
    # for the same authenticated pipe (status and camera ports only).
    gateway.further = direct_gateway.further = further_printers.Destinations(
        Path(gateway_config).parent/further_printers.NAME, gateway.direct_key)
    if len(host.targets) != 1: raise ValueError('invalid_host_config')
    # Host config uses targets as a private config validation envelope only;
    # its companion public endpoint contains no credentials.
    route = urlsplit(endpoint).path
    private = host_config.parent
    if route == '/studio/v1/host':
        # Transition: a Mac that still holds its original pairing keeps serving
        # it exactly as before, so the Mac, the iPad and the relay can be updated
        # on different days. Pairing again always writes a v3 endpoint, and the
        # relay then stops admitting the old route (LEGACY_DISABLED).
        server = await asyncio.start_server(guarded_tunnel(private, gateway.handle), '127.0.0.1', 0, limit=MAX_HEADER)
    elif route == '/studio/v3/host':
        if gateway.authorization == host.authorization or gateway.direct_key == host.direct_key:
            raise ValueError('independent_gateway_host_credentials_required')
        # The v3 carrier connects to a bounded TLS-only local entry. Gateway auth
        # and direct-link material are never parsed by the relay or raw carrier.
        for name in ('controller.pem', 'controller-key.pem'):
            read_file(private / name, private=True, maximum=16384)
        envelope = MacGatewayV3(server_context(private/'controller.pem', private/'controller-key.pem'), gateway)
        async def tls_entry(reader, writer):
            await envelope.serve(StreamPair(reader, writer))
        server = await asyncio.start_server(guarded_tunnel(private, tls_entry), '127.0.0.1', 0, limit=MAX_HEADER, backlog=16)
    else:
        raise ValueError('remote_pairing_upgrade_required')
    async with server, await asyncio.start_server(guarded_tunnel(private, direct_gateway.handle), '127.0.0.1', 0,
                                                  limit=MAX_HEADER) as direct_listener:
        port = server.sockets[0].getsockname()[1]
        # Signaling arrives through the relay gateway; tunnels use the direct one.
        # Certificate and key live beside the host config in the private directory.
        gateway.direct = await start_direct(host_config.parent, direct_listener.sockets[0].getsockname()[1])
        try:
            await WebSocketConnector(endpoint, host.authorization.decode(), port, health_path=private/"connector-health.json",
                                     mobile_connections=presence).run()
        finally:
            if gateway.direct is not None:
                await gateway.direct.aclose()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--gateway-config', type=Path, required=True)
    parser.add_argument('--host-config', type=Path, required=True)
    args = parser.parse_args()
    try: asyncio.run(run(args.gateway_config, args.host_config))
    except KeyboardInterrupt: pass
    except (TerminalConnectorError, ssl.SSLCertVerificationError, ValueError):
        # Configuration/trust/authorization failures need attention, not a
        # launchd retry storm. Unexpected crashes remain nonzero and restart.
        report('remote_connector_configuration_or_authorization_failed')
        return
    except OSError:
        report('remote_connector_runtime_failed')
        raise SystemExit(1) from None


if __name__ == '__main__': main()
