"""Bounded synthetic wire test against local workerd (never a real printer)."""
import asyncio
import argparse
import base64
from pathlib import Path
import contextlib
import json
import os
import time
from websockets.asyncio.client import connect
from websockets.exceptions import InvalidStatus
from controller.remote_access import Gateway, MAX_HEADER, credentials
from controller.remote_websocket import PROTOCOL
from controller.websocket_flow import pump

async def main(endpoint=None, credentials_file=None, payload_bytes=1024*1024):
    if not 1 <= payload_bytes <= 64*1024*1024:
        raise ValueError('synthetic_payload_out_of_range')
    auth = credentials('synthetic-client-0001','a'*64).decode()
    hostauth = credentials('synthetic-host-0001','b'*64).decode()
    root = endpoint or 'ws://127.0.0.1:9853/studio/v1/'
    if credentials_file:
        values=json.loads(Path(credentials_file).read_bytes());auth=values['APP_AUTH'];hostauth=values['HOST_AUTH']
    app_user, app_secret = base64.b64decode(auth[6:]).decode().split(':',1)
    count = 0
    async def echo(reader, writer):
        nonlocal count
        count += 1
        try:
            while data := await reader.read(65536): writer.write(data); await writer.drain()
        finally: writer.close()
    origin = await asyncio.start_server(echo,'127.0.0.1',0)
    target = f'127.0.0.1:{origin.sockets[0].getsockname()[1]}'
    gateway = Gateway(app_user,app_secret,[target])
    local = await asyncio.start_server(gateway.handle,'127.0.0.1',0,limit=MAX_HEADER)
    gateway_port = local.sockets[0].getsockname()[1]
    def ws(path, credential):
        return connect(root+path,additional_headers={'Authorization':credential},subprotocols=[PROTOCOL],proxy=None,compression=None,max_size=65536)
    try:
        for credential in ['Basic wrong',hostauth]:
            try:
                async with ws('stream',credential): raise AssertionError('unauthorized upgrade')
            except InvalidStatus as error: assert error.response.status_code == 401
        async with ws('host',hostauth) as host:
            async def serve():
                assert await asyncio.wait_for(host.recv(),2) == 'paired'
                reader,writer=await asyncio.open_connection('127.0.0.1',gateway_port)
                try: await pump(host,reader,writer)
                finally: writer.close()
            task=asyncio.create_task(serve())
            async with ws('stream',auth) as app:
                bridge_tasks=[]
                async def bridge(reader,writer):
                    current=asyncio.current_task();bridge_tasks.append(current)
                    try: await pump(app,reader,writer)
                    finally: writer.close()
                front=await asyncio.start_server(bridge,'127.0.0.1',0)
                reader,writer=await asyncio.open_connection('127.0.0.1',front.sockets[0].getsockname()[1])
                started=time.monotonic()
                writer.write(f'CONNECT {target} HTTP/1.1\r\nHost: {target}\r\nProxy-Authorization: {auth}\r\n\r\n'.encode());await writer.drain()
                assert (await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'),5)).startswith(b'HTTP/1.1 200')
                payload=b'\x16\x03\x03\x00\x05hello'+os.urandom(payload_bytes)
                # Drain the echo concurrently so a large transfer cannot deadlock
                # against the reader's bounded buffer while write.drain waits.
                reply=asyncio.create_task(reader.readexactly(len(payload)))
                try:
                    writer.write(payload)
                    await asyncio.wait_for(writer.drain(),240)
                    assert await asyncio.wait_for(reply,240) == payload
                finally:
                    reply.cancel();await asyncio.gather(reply,return_exceptions=True)
                elapsed=time.monotonic()-started
                writer.close();await writer.wait_closed()
                front.close();await front.wait_closed()
                for item in bridge_tasks:item.cancel()
                await asyncio.gather(*bridge_tasks,return_exceptions=True)
            task.cancel();await asyncio.gather(task,return_exceptions=True)
        assert count == 1
        print(json.dumps({'success':True,'bytes_echoed':len(payload),'elapsed_seconds':round(elapsed,3),'origin_connections':count,'unauthorized_denied':2,'printer_commands':0}))
    finally:
        local.close();origin.close();await local.wait_closed();await origin.wait_closed()

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--endpoint');p.add_argument('--credentials')
    p.add_argument('--payload-bytes',type=int,default=1024*1024);a=p.parse_args()
    asyncio.run(main(a.endpoint,a.credentials,a.payload_bytes))
