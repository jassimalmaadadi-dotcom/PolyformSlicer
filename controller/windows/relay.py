"""Self-enrollment and reuse of the companion's authenticated v3 relay carrier."""
import asyncio
import base64
import hashlib
import http.client
import re
import secrets
import ssl
import time
import uuid
from urllib.parse import urlsplit

from controller.remote_access import Gateway, MAX_HEADER, credentials
from controller.remote_gateway_tls import MacGatewayV3, StreamPair, server_context

from .pairing import canonical, object_of

ENROLL = "/studio/v3/enroll"


class RelayError(ValueError):
    pass


def url_b64(data):
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def url_unb64(value, count):
    if type(value) is not str or re.fullmatch(r"[A-Za-z0-9_-]+", value) is None:
        raise RelayError("invalid_relay_response")
    data = base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
    if len(data) != count or url_b64(data) != value:
        raise RelayError("invalid_relay_response")
    return data


def verifier(role, secret):
    return hashlib.sha256(f"studio-relay/3/{role}-secret\0{secret}".encode()).hexdigest()


def route_for(challenge):
    digest = hashlib.sha256(b"studio-relay/3/route" + challenge).digest()
    return base64.b32encode(digest[:16]).decode("ascii").rstrip("=").lower()


def solve(challenge, app, host, difficulty, cancelled):
    limit = 1 << (256 - difficulty)
    prefix = hashlib.sha256(b"studio-relay/3/enroll-work" + challenge)
    suffix = (app + host).encode("ascii")
    for candidate in range(1 << 40):
        if not candidate % 4096 and cancelled.is_set():
            raise RelayError("cancelled")
        work = candidate.to_bytes(16, "big")
        step = prefix.copy()
        step.update(work + suffix)
        if int.from_bytes(step.digest(), "big") < limit:
            return url_b64(work)
    raise RelayError("enrollment_work_limit")


def exchange(host, method, path, payload=None):
    context = ssl.create_default_context()
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    connection = http.client.HTTPSConnection(host, context=context, timeout=15)
    try:
        headers = {"Content-Type": "application/json"} if payload is not None else {}
        connection.request(method, path, body=payload, headers=headers)
        response = connection.getresponse()
        body = response.read(16385)
        if len(body) > 16384:
            raise RelayError("invalid_relay_response")
        return response.status, body
    finally:
        connection.close()


def enroll(vault, host, cancelled, *, request=exchange):
    """Persist pending secrets across network interruption and idempotent retry."""
    if not valid_relay_host(host):
        raise RelayError("invalid_relay_host")
    stale = vault.read("pending")
    if stale is not None and (stale["host"] != host or not 0 <= time.time() - stale["created"] < 600):
        vault.remove("pending")
    for attempt in range(2):
        pending = vault.read("pending")
        if pending is None:
            status, raw = request(host, "GET", ENROLL)
            if status != 200:
                raise RelayError("relay_unavailable")
            answer = object_of(raw, ("challenge", "difficulty", "expires_in", "kind", "schema_version"))
            if (
                answer["kind"] != "studio_enroll_challenge" or type(answer["schema_version"]) is not int
                or answer["schema_version"] != 1 or type(answer["difficulty"]) is not int
                or not 16 <= answer["difficulty"] <= 26 or type(answer["expires_in"]) is not int
            ):
                raise RelayError("invalid_relay_response")
            url_unb64(answer["challenge"], 48)
            pending = {
                "host": host, "challenge": answer["challenge"], "difficulty": answer["difficulty"],
                "app_secret": secrets.token_hex(32), "host_secret": secrets.token_hex(32),
                "work": None, "created": time.time(),
            }
            vault.write("pending", pending)
        challenge = url_unb64(pending["challenge"], 48)
        app = verifier("app", pending["app_secret"])
        connector = verifier("host", pending["host_secret"])
        # Older previews cached an eight-byte nonce; the v3 relay requires sixteen.
        if pending["work"] is None or len(pending["work"]) != 22:
            pending["work"] = solve(challenge, app, connector, pending["difficulty"], cancelled)
            vault.write("pending", pending)
        if cancelled.is_set():
            raise RelayError("cancelled")
        payload = canonical({"app_verifier": app, "host_verifier": connector, "kind": "studio_enroll",
                             "client": "companion/1.1.0", "schema_version": 1, "work": pending["work"],
                             "challenge": pending["challenge"]})
        status, raw = request(host, "POST", ENROLL, payload)
        if status == 409 and attempt == 0:
            vault.remove("pending")
            continue
        if status not in (200, 201):
            if status in (400, 403, 409, 413, 415):
                vault.remove("pending")
            raise RelayError("relay_unavailable")
        answer = object_of(raw, ("app_username", "host_username", "idle_expiry_days", "kind", "route", "schema_version"))
        route = route_for(challenge)
        if (
            answer["kind"] != "studio_relay_route" or type(answer["schema_version"]) is not int
            or answer["schema_version"] != 1 or answer["route"] != route
            or answer["app_username"] != "sr3a-" + route or answer["host_username"] != "sr3h-" + route
        ):
            vault.remove("pending")
            raise RelayError("invalid_relay_response")
        return {"schema_version": 2, "kind": "studio_remote_activation", "activation_id": str(uuid.uuid4()),
                "proxy_host": host, "app_username": "sr3a-" + route, "app_secret": pending["app_secret"],
                "host_username": "sr3h-" + route, "host_secret": pending["host_secret"], "remote_protocol": 3}
    raise RelayError("relay_unavailable")


def valid_relay_host(host):
    return isinstance(host, str) and len(host) <= 253 and bool(re.fullmatch(
        r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+", host
    )) and bool(re.search("[a-z]", host.rsplit(".", 1)[1]))


def endpoint_for(activation):
    host = activation["proxy_host"]
    if not valid_relay_host(host):
        raise RelayError("invalid_relay_host")
    return urlsplit("wss://" + host + "/studio/v3/host").geturl()


async def run_carrier(state, context, cancelled, update, *, additional_targets=None, mobile_connections=None,
                      update_gate=None, connector_factory=None, gateway_factory=Gateway):
    from controller.remote_websocket_connector import WebSocketConnector

    activation = state["activation"]
    printer = state["printer"]["host"]
    gateway = gateway_factory(
        state["gateway_user"], state["gateway_secret"], ["127.0.0.1:9443", printer + ":8883", printer + ":322"],
        aliases={state["hostname"] + ":9443": "127.0.0.1:9443"}
    )
    gateway.mobile_connections = mobile_connections
    if additional_targets is not None:
        gateway.further = additional_targets
    envelope = MacGatewayV3(context, gateway)

    async def tls_entry(reader, writer):
        if update_gate is not None and not update_gate.enter():
            writer.close()
            return
        try:
            await envelope.serve(StreamPair(reader, writer))
        finally:
            if update_gate is not None:
                update_gate.leave()

    authorization = credentials(activation["host_username"], activation["host_secret"]).decode("ascii")
    factory = connector_factory or WebSocketConnector
    async with await asyncio.start_server(tls_entry, "127.0.0.1", 0, limit=MAX_HEADER, backlog=16) as server:
        connector = factory(endpoint_for(activation), authorization, server.sockets[0].getsockname()[1])
        task = asyncio.create_task(connector.run())
        try:
            while True:
                if task.done():
                    task.result()
                    return
                if cancelled.is_set():
                    return
                update(connector.ready_carriers > 0, connector.route_gone)
                await asyncio.sleep(0.5)
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            update(False, connector.route_gone)


def relay_context(certificate, key):
    return server_context(certificate, key)
