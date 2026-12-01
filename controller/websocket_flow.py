"""Bounded 64 KiB frames per direction, each acknowledged after local drain.

A studio-stream-v1 stream allows one unacknowledged data frame per direction;
studio-stream-v2 allows eight. Acknowledgements are per frame and strictly in
order. The relay enforces the same window and closes the stream on violation.
"""
import asyncio
import struct

MAX_FRAME = 65536
MAX_PAYLOAD = MAX_FRAME - 5
# Same per-direction wire-byte bound as the relay, including data-frame headers.
MAX_STREAM_BYTES = 2 * 1024 * 1024 * 1024


def packet(kind, sequence, payload=b''):
    if kind not in (0, 1) or not 1 <= sequence <= 0xffffffff:
        raise ValueError('invalid_frame')
    if (kind == 0 and not 1 <= len(payload) <= MAX_PAYLOAD) or (kind == 1 and payload):
        raise ValueError('invalid_frame')
    return bytes([kind]) + struct.pack('!I', sequence) + payload


def unpack(data):
    if not isinstance(data, bytes) or not 5 <= len(data) <= MAX_FRAME:
        raise ValueError('invalid_frame')
    kind, sequence = data[0], struct.unpack('!I', data[1:5])[0]
    packet(kind, sequence, data[5:])
    return kind, sequence, data[5:]


WINDOWS = (1, 8)


async def pump(websocket, reader, writer, *, timeout=90, lifetime=None, window=1):
    if window not in WINDOWS or type(window) is not int:
        raise ValueError('invalid_window')
    # None selects progress-idle + finite byte/sequence bounds, not an absolute life.
    # Explicit finite lifetime remains supported for callers that require it.
    sent_bytes = received_bytes = 0
    sent = 0
    acked = 0
    received = 0
    progress = asyncio.Event()  # Set whenever an acknowledgement arrives.
    loop = asyncio.get_running_loop()
    last_progress = loop.time()

    async def idle_watchdog():
        while True:
            remaining = timeout - (loop.time() - last_progress)
            if remaining <= 0: raise asyncio.TimeoutError('stream_idle')
            await asyncio.sleep(remaining)

    async def until_acked(limit):
        # Each acknowledgement restarts the wait; a silent peer times out.
        while sent - acked > limit:
            progress.clear()
            await asyncio.wait_for(progress.wait(), timeout)

    async def inbound():
        nonlocal received, acked, last_progress, received_bytes
        while True:
            kind, sequence, payload = unpack(await websocket.recv())
            if kind == 1:
                if sequence != acked + 1 or sequence > sent:
                    raise ValueError('unexpected_ack')
                acked = sequence
                last_progress = loop.time()
                progress.set()
            else:
                if sequence != received + 1: raise ValueError('unexpected_sequence')
                received_bytes += len(payload) + 5
                if received_bytes > MAX_STREAM_BYTES: raise ValueError('stream_byte_budget')
                received = sequence
                writer.write(payload)
                await asyncio.wait_for(writer.drain(), timeout)
                last_progress = loop.time()
                await asyncio.wait_for(websocket.send(packet(1, sequence)), timeout)

    async def outbound():
        nonlocal sent, sent_bytes
        while True:
            # Read local bytes only when the window has room. Uploads need not
            # receive application data while the peer is consuming the body.
            # The shared watchdog measures either direction.
            await until_acked(window - 1)
            payload = await reader.read(MAX_PAYLOAD)
            if not payload:
                # As with one frame, the stream ends only after the peer has
                # acknowledged every frame sent.
                await until_acked(0)
                return
            sent_bytes += len(payload) + 5
            if sent_bytes > MAX_STREAM_BYTES: raise ValueError('stream_byte_budget')
            sent += 1
            await asyncio.wait_for(websocket.send(packet(0, sent, payload)), timeout)

    tasks = [asyncio.create_task(inbound()), asyncio.create_task(outbound()),
             asyncio.create_task(idle_watchdog())]
    try:
        done, _ = await asyncio.wait(tasks, timeout=lifetime, return_when=asyncio.FIRST_COMPLETED)
        for task in done: task.result()
    finally:
        for task in tasks: task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
