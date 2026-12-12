#!/usr/bin/env python3
"""Isolated resumption fixture: loopback only, no production credentials.

The same-context mode intentionally shares one SSLContext between control/data.
Negative modes use independent contexts, with either the same certificate or a
different identity under the same ephemeral CA. Only actual session_reused=True
allows listing bytes. Session keys/tickets never leave SSL's in-memory objects.
"""
import json
import os
import pathlib
import socket
import ssl
import stat
import subprocess
import sys


def emit(value):
    print(json.dumps(value, sort_keys=True), flush=True)


def openssl(*arguments):
    subprocess.run(["/usr/bin/openssl", *map(str, arguments)], check=True, timeout=8,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def write_new(path, text):
    with path.open("x", encoding="ascii") as handle:
        handle.write(text)


def identities(directory, *, v1=False):
    ca_config = directory / "ca.cnf"
    write_new(ca_config, """[req]
distinguished_name=subject
x509_extensions=extensions
prompt=no
[subject]
CN=FTP Synthetic Test Root
[extensions]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
""")
    ca_key, ca_pem = directory / "ca.key", directory / "ca.pem"
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "1",
            "-config", ca_config, "-keyout", ca_key, "-out", ca_pem)
    openssl("x509", "-in", ca_pem, "-outform", "DER", "-out", directory / "ca.der")
    # For v1, issue a second certificate with the same CN from the same CA.
    # A different printer key must fail even when both the name and chain match.
    second = ("replacement", "SYNTHETICTEST") if v1 else ("wrong", "DIFFERENTTEST")
    for stem, name in (("control", "SYNTHETICTEST"), second):
        request_config = directory / (stem + ".cnf")
        write_new(request_config, """[req]
distinguished_name=subject
prompt=no
[subject]
CN=""" + name + """
[extensions]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:""" + name + "\n")
        key, request, cert = (directory / (stem + suffix) for suffix in (".key", ".csr", ".pem"))
        openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-sha256", "-config", request_config,
                "-keyout", key, "-out", request)
        extensions = [] if v1 else ["-extfile", request_config, "-extensions", "extensions"]
        openssl("x509", "-req", "-in", request, "-CA", ca_pem, "-CAkey", ca_key, "-CAcreateserial",
                "-days", "1", "-sha256", *extensions, "-out", cert)
        openssl("x509", "-in", cert, "-outform", "DER", "-out", directory / (stem + ".der"))
        write_new(directory / (stem + "-chain.pem"), cert.read_text(encoding="ascii") + ca_pem.read_text(encoding="ascii"))


def tls_context(directory, stem, version):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    selected = ssl.TLSVersion.TLSv1_2 if version == "1.2" else ssl.TLSVersion.TLSv1_3
    context.minimum_version = context.maximum_version = selected
    # Tickets are intentionally enabled. Each independently-created SSLContext
    # has its own state; no ticket keys or session cache are copied between them.
    context.options &= ~ssl.OP_NO_TICKET
    context.num_tickets = 2
    context.load_cert_chain(str(directory / (stem + "-chain.pem")), str(directory / (stem + ".key")))
    return context


def command(stream, expected):
    received = bytearray()
    while len(received) < 64:
        byte = stream.recv(1)
        if not byte:
            return False
        received.extend(byte)
        if byte == b"\n":
            return bytes(received) == expected
    return False


def main():
    os.umask(0o077)
    if len(sys.argv) != 5 or sys.argv[1] not in ("1.2", "1.3") or sys.argv[2] not in ("same_context", "separate_context", "wrong_identity") or sys.argv[3] not in ("empty", "names"):
        raise ValueError("fixture_arguments")
    if not ssl.HAS_TLSv1_3:
        emit({"event": "unavailable", "reason": "python_requires_tls13"})
        return 2
    version, mode, payload_kind, path = sys.argv[1:]
    directory = pathlib.Path(path)
    metadata = directory.lstat()
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.geteuid() or stat.S_IMODE(metadata.st_mode) != 0o700:
        raise ValueError("fixture_directory")
    identities(directory)
    control_context = tls_context(directory, "control", version)
    data_context = control_context if mode == "same_context" else tls_context(directory, "wrong" if mode == "wrong_identity" else "control", version)
    listeners, streams = [], []
    result = {"event": "result", "mode": mode, "control_tls": None, "data_tls": None,
              "control_session_reused": None, "data_session_reused": None,
              "noop_received": False, "nlst_root_received": False, "data_handshake_complete": False,
              "listing_bytes_sent": 0, "peer_close_notify": False, "peer_tcp_eof": False,
              "client_data_application_observed": False, "sent_150": False, "sent_226": False,
              "sent_522": False, "outcome": "fixture_not_connected"}
    control = None
    try:
        for _ in range(2):
            listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(5)
            listeners.append(listener)
        emit({"event": "ready", "control_port": listeners[0].getsockname()[1], "data_port": listeners[1].getsockname()[1]})
        raw_control, address = listeners[0].accept()
        if address[0] != "127.0.0.1":
            raise ValueError("non_loopback_peer")
        raw_control.settimeout(5)
        control = control_context.wrap_socket(raw_control, server_side=True)
        streams.append(control)
        result["control_tls"] = control.version()
        result["control_session_reused"] = control.session_reused
        control.sendall(b"220 Synthetic ready\r\n")
        if not command(control, b"NOOP\r\n"):
            result["outcome"] = "control_stopped_before_noop"
            return result
        result["noop_received"] = True
        # The client's reads drive TLS 1.3 post-handshake ticket processing.
        # No sleep is used as evidence that a ticket is available.
        control.sendall(b"200 Synthetic ticket barrier\r\n")
        if not command(control, b"NLST /\r\n"):
            result["outcome"] = "control_stopped_before_listing"
            return result
        result["nlst_root_received"] = True
        control.sendall(b"150 Synthetic data opening\r\n")
        result["sent_150"] = True
        raw_data, address = listeners[1].accept()
        if address[0] != "127.0.0.1":
            raise ValueError("non_loopback_peer")
        raw_data.settimeout(5)
        try:
            data = data_context.wrap_socket(raw_data, server_side=True)
        except ssl.SSLError:
            raw_data.close()
            result["outcome"] = "data_handshake_rejected"
            return result
        streams.append(data)
        result["data_handshake_complete"] = True
        result["data_tls"] = data.version()
        result["data_session_reused"] = data.session_reused
        if not data.session_reused:
            result["outcome"] = "fresh_session_refused"
            try:
                control.sendall(b"522 Synthetic data session was not resumed\r\n")
                result["sent_522"] = True
            except (OSError, ssl.SSLError):
                pass
            return result
        payload = b"" if payload_kind == "empty" else b"synthetic.gcode.3mf\r\nsynthetic-folder\r\n"
        if payload:
            data.sendall(payload)
        result["listing_bytes_sent"] = len(payload)
        data.settimeout(2)
        try:
            raw = data.unwrap()
            streams.append(raw)
            result["peer_close_notify"] = True
            raw.settimeout(2)
            extra = raw.recv(1)
            result["peer_tcp_eof"] = extra == b""
            result["client_data_application_observed"] = bool(extra)
            if extra:
                result["outcome"] = "unexpected_data_write"
            else:
                control.sendall(b"226 Synthetic resumed listing complete\r\n")
                result["sent_226"] = True
                result["outcome"] = "resumed_listing_complete"
        except (socket.timeout, TimeoutError):
            result["outcome"] = "shutdown_timeout"
        except ssl.SSLError as error:
            result["client_data_application_observed"] = getattr(error, "reason", "") == "APPLICATION_DATA_AFTER_CLOSE_NOTIFY"
            result["outcome"] = "tls_shutdown_error"
        return result
    except (OSError, ssl.SSLError):
        result["outcome"] = "fixture_transport_stopped"
        return result
    finally:
        # Final result is emitted before teardown, so teardown cannot fabricate
        # session acceptance or reciprocal close evidence.
        emit(result)
        for stream in streams + listeners:
            try:
                stream.close()
            except OSError:
                pass


if __name__ == "__main__":
    try:
        outcome = main()
        sys.exit(outcome if isinstance(outcome, int) else 0)
    except Exception:
        emit({"event": "fixture_error", "reason": "fixture_failed"})
        sys.exit(1)
