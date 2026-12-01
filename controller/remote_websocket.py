"""Bounded WebSocket carrier for a named Cloudflare Tunnel.

Bind only to loopback. Cloudflare exposes this authenticated carrier, never the
controller API. Each WebSocket owns exactly one existing CONNECT gateway stream;
TLS validation, target restrictions and application command recovery stay intact.
No reconnection or byte replay is performed here.
"""
import argparse
import asyncio
import contextlib
import hmac
import logging
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed
from .remote_access import CHUNK, MAX_HEADER, load_config
from .websocket_flow import pump

PATH = '/studio/v1/stream'
PROTOCOL = 'studio-stream-v1'


class WebSocketGateway:
    def __init__(self, gateway, gateway_port, *, idle_timeout=90, lifetime=None):
        self.gateway = gateway
        self.gateway_port = gateway_port
        self.idle_timeout = idle_timeout
        self.lifetime = lifetime
        self.active = 0

    def admit(self, connection, request):
        # Refuse browsers, duplicate authentication, URL credentials and all
        # unrelated paths before opening any local socket. No request is logged.
        auth = request.headers.get_all('Authorization')
        valid = (len(auth) == 1 and auth[0].isascii() and
                 hmac.compare_digest(auth[0].encode(), self.gateway.authorization))
        if not valid:
            return connection.respond(HTTPStatus.UNAUTHORIZED, 'Unauthorized\n')
        if request.path != PATH or request.headers.get_all('Origin'):
            return connection.respond(HTTPStatus.FORBIDDEN, 'Forbidden\n')
        if self.active >= self.gateway.max_connections:
            return connection.respond(HTTPStatus.SERVICE_UNAVAILABLE, 'Unavailable\n')
        return None

    async def handle(self, websocket):
        writer = None
        pumps = []
        if self.active >= self.gateway.max_connections:
            await websocket.close(code=1013)
            return
        self.active += 1
        try:
            if websocket.subprotocol != PROTOCOL:
                return
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection('127.0.0.1', self.gateway_port), 5)

            await pump(websocket, reader, writer, timeout=self.idle_timeout, lifetime=self.lifetime)
        except (ConnectionClosed, OSError, asyncio.TimeoutError, ValueError):
            pass
        finally:
            for task in pumps:
                task.cancel()
            if pumps:
                await asyncio.gather(*pumps, return_exceptions=True)
            if writer:
                writer.close()
                with contextlib.suppress(OSError, asyncio.TimeoutError):
                    await asyncio.wait_for(writer.wait_closed(), 1)
            await websocket.close()
            self.active -= 1

    async def listen(self, port=0, **kwargs):
        # Never let library debug logging include handshake credentials/payload.
        logger = logging.Logger('studio.remote.websocket')
        logger.addHandler(logging.NullHandler())
        logger.propagate = False
        return await serve(self.handle, '127.0.0.1', port, process_request=self.admit,
                           subprotocols=[PROTOCOL], origins=[None], compression=None,
                           max_size=CHUNK, max_queue=2, write_limit=CHUNK,
                           open_timeout=5, close_timeout=1, ping_interval=20,
                           ping_timeout=20, server_header=None, logger=logger, **kwargs)


async def run(config, port):
    gateway = load_config(config)
    server = await asyncio.start_server(gateway.handle, '127.0.0.1', 0, limit=MAX_HEADER)
    async with server:
        carrier = WebSocketGateway(gateway, server.sockets[0].getsockname()[1])
        async with await carrier.listen(port):
            await asyncio.Future()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--port', type=int, default=9823)
    args = parser.parse_args()
    if not 1024 <= args.port <= 65535:
        parser.error('invalid_port')
    try:
        asyncio.run(run(args.config, args.port))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError):
        raise SystemExit('websocket_gateway_start_failed') from None


if __name__ == '__main__':
    main()
