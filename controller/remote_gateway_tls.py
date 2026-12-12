"""V3 Mac TLS envelope. No config mutation or plaintext/legacy fallback.
The raw stream is the existing opaque relay byte carrier; Gateway receives only
TLS-decrypted CONNECT/inner TLS. Uses Python ssl, never custom record crypto.
"""
import asyncio
import hashlib
import hmac
import ssl
from dataclasses import dataclass
from controller.remote_access import MAX_HEADER, CHUNK, credentials, direct_tag_key

ALPN = 'studio-mac-gateway-3'
MOBILE_ALPNS = {ALPN + '-' + role: role for role in ('ipad', 'iphone')}
class Refused(ValueError): pass

@dataclass(frozen=True)
class PairingV3:
    relay_user: str
    relay_secret: str
    mac_user: str
    mac_secret: str
    mac_leaf_sha256: str
    schema_version: int = 3
    def __post_init__(self):
        relay, mac = credentials(self.relay_user,self.relay_secret), credentials(self.mac_user,self.mac_secret)
        if self.schema_version != 3 or self.relay_secret == self.mac_secret or hmac.compare_digest(relay,mac):
            raise Refused('independent_v3_credentials_required')
        if len(self.mac_leaf_sha256)!=64 or any(c not in '0123456789abcdef' for c in self.mac_leaf_sha256):
            raise Refused('invalid_mac_pin')
    @property
    def relay_authorization(self): return credentials(self.relay_user,self.relay_secret)
    @property
    def mac_authorization(self): return credentials(self.mac_user,self.mac_secret)
    @property
    def direct_key(self): return direct_tag_key(self.mac_secret)

def server_context(cert,key,*,alpn=True):
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version=ssl.TLSVersion.TLSv1_2
    ctx.options |= ssl.OP_NO_COMPRESSION | ssl.OP_NO_TICKET
    if alpn:ctx.set_alpn_protocols([*MOBILE_ALPNS, ALPN])
    ctx.load_cert_chain(cert,key)
    return ctx

def client_context(cafile,*,alpn=True):
    # Standard CA/hostname validation AND the pairing-bound exact leaf pin.
    ctx=ssl.create_default_context(cafile=str(cafile))
    ctx.minimum_version=ssl.TLSVersion.TLSv1_2
    ctx.options |= ssl.OP_NO_COMPRESSION | ssl.OP_NO_TICKET
    if alpn:ctx.set_alpn_protocols([ALPN])
    return ctx

class TLSStream:
    """A single-owner async stream adapter over standard TLS MemoryBIO.
    One reader plus one writer on one event loop, as Gateway already requires.
    No full-message buffering; encrypted reads/chunks are bounded by CHUNK.
    """
    def __init__(self,raw,context,*,server=False,hostname=None,pin=None,require_alpn=True):
        self.raw=raw;self.incoming=ssl.MemoryBIO();self.outgoing=ssl.MemoryBIO()
        self.tls=context.wrap_bio(self.incoming,self.outgoing,server_side=server,server_hostname=None if server else hostname)
        self.pin=pin;self.require_alpn=require_alpn;self.ready=False;self.closed=False;self.buffer=bytearray()
    def _flush(self):
        while self.outgoing.pending:self.raw.write(self.outgoing.read(min(CHUNK,self.outgoing.pending)))
    async def _receive(self):
        data=await self.raw.read(CHUNK)
        if data:self.incoming.write(data)
        else:self.incoming.write_eof()
    async def handshake(self):
        try:
            while True:
                try:self.tls.do_handshake();self._flush();await self.raw.drain();break
                except ssl.SSLWantReadError:self._flush();await self.raw.drain();await self._receive()
            negotiated = self.tls.selected_alpn_protocol()
            if self.require_alpn and negotiated not in (*MOBILE_ALPNS, ALPN):
                raise Refused('v3_alpn_required')
            self.mobile_device_class = MOBILE_ALPNS.get(negotiated)
            if self.pin is not None:
                actual=hashlib.sha256(self.tls.getpeercert(binary_form=True)).hexdigest()
                if not hmac.compare_digest(actual,self.pin):raise Refused('mac_pin_mismatch')
            self.ready=True
        except BaseException:self.close();raise
    def write(self,data):
        if not self.ready or self.closed:raise Refused('tls_not_ready')
        view=memoryview(data)
        while view:
            sent=self.tls.write(view[:CHUNK]);view=view[sent:];self._flush()
    async def drain(self):await self.raw.drain()
    async def read(self,n=CHUNK):
        if self.buffer:
            data=bytes(self.buffer[:n]);del self.buffer[:n];return data
        while True:
            try:
                data=self.tls.read(min(n,CHUNK));self._flush();await self.raw.drain();return data
            except ssl.SSLWantReadError:self._flush();await self.raw.drain();await self._receive()
            except ssl.SSLZeroReturnError:return b''
    async def readexactly(self,n):
        data=bytearray()
        while len(data)<n:
            part=await self.read(n-len(data))
            if not part:raise asyncio.IncompleteReadError(bytes(data),n)
            data.extend(part)
        return bytes(data)
    async def readuntil(self,separator=b'\r\n\r\n'):
        data=bytearray()
        while True:
            pos=data.find(separator)
            if pos>=0:
                end=pos+len(separator);self.buffer[:0]=data[end:];return bytes(data[:end])
            if len(data)>MAX_HEADER:raise asyncio.LimitOverrunError('header_too_large',len(data))
            part=await self.read(CHUNK)
            if not part:raise asyncio.IncompleteReadError(bytes(data),None)
            data.extend(part)
    def close(self):
        if not self.closed:self.closed=True;self.raw.close()
    async def wait_closed(self):await self.raw.wait_closed()

class MacGatewayV3:
    """Actual existing Gateway behind a TLS-only entry; no cleartext fallback."""
    def __init__(self,context,gateway,pairing=None,*,handshake_timeout=5):
        self.context=context;self.gateway=gateway;self.handshake_timeout=handshake_timeout
        self.mac_authorization=pairing.mac_authorization if pairing is not None else gateway.authorization
        self.mac_direct_key=pairing.direct_key if pairing is not None else gateway.direct_key
        if not self.bound_gateway():raise Refused('gateway_mac_identity_mismatch')
        self.accepted=0;self.refused=0;self.active=0
        self.maximum=gateway.max_connections
    def bound_gateway(self):
        auth,key=self.gateway.authorization,self.gateway.direct_key
        return isinstance(auth,bytes) and isinstance(key,bytes) and hmac.compare_digest(auth,self.mac_authorization) and hmac.compare_digest(key,self.mac_direct_key)
    async def serve(self,raw):
        # Refuse even a post-construction reconfiguration before TLS allocation.
        if not self.bound_gateway():
            self.refused+=1;raw.close();await raw.wait_closed();return
        # Bound the new pre-auth TLS allocation as well as Gateway's existing
        # authenticated stream count. Check/increment precede any suspension.
        if self.active>=self.maximum:
            self.refused+=1;raw.close();await raw.wait_closed();return
        self.active+=1;stream=None
        try:
            stream=TLSStream(raw,self.context,server=True)
            await asyncio.wait_for(stream.handshake(),self.handshake_timeout)
            self.accepted+=1
            await self.gateway.handle(stream,stream)
        except (OSError,Refused,asyncio.TimeoutError):self.refused+=1
        finally:
            self.active-=1
            if stream is not None:stream.close();await stream.wait_closed()
            else:raw.close();await raw.wait_closed()

async def open_v3(raw,context,pairing,*,hostname='localhost',handshake_timeout=5):
    # Relay admission occurs outside this stream. Never send the Mac credential
    # until Mac TLS/pin/ALPN is verified; this function sends no relay credential.
    # The injected context must retain the strict factory's trust policy.
    # Fail before TLS construction/network bytes, not just before Basic auth.
    if (not isinstance(context,ssl.SSLContext) or context.verify_mode!=ssl.CERT_REQUIRED
            or not context.check_hostname or context.minimum_version<ssl.TLSVersion.TLSv1_2):
        raw.close()
        raise Refused('strict_mac_tls_context_required')
    stream=TLSStream(raw,context,hostname=hostname,pin=pairing.mac_leaf_sha256)
    await asyncio.wait_for(stream.handshake(),handshake_timeout)
    return stream

def connect_request(pairing,target):
    # Targets are still accepted/refused by unchanged Gateway.parse_connect.
    if not isinstance(target,str)or'\r'in target or'\n'in target:raise Refused('invalid_target')
    return ('CONNECT '+target+' HTTP/1.1\r\nHost: '+target+'\r\nProxy-Authorization: ').encode('ascii')+pairing.mac_authorization+b'\r\n\r\n'

class StreamPair:
    """Borrow an asyncio reader/writer as the bounded TLS transport."""
    def __init__(self, reader, writer): self.reader, self.writer = reader, writer
    async def read(self, count): return await self.reader.read(count)
    def write(self, data): self.writer.write(data)
    async def drain(self): await self.writer.drain()
    def close(self): self.writer.close()
    async def wait_closed(self):
        try: await asyncio.wait_for(self.writer.wait_closed(), 1)
        except (OSError, asyncio.TimeoutError): pass
