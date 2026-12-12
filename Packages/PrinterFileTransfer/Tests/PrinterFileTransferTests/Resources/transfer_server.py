#!/usr/bin/env python3
"""Bounded loopback fixture. Ephemeral test CA/credentials only; never a printer."""
import hashlib
import importlib.util
import json
import pathlib
import re
import socket
import ssl
import sys
import time

helper, directory, version, mode = sys.argv[1:]
spec = importlib.util.spec_from_file_location("audited_fixture", helper)
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
directory = pathlib.Path(directory)
fixture.identities(directory, v1=mode == "legacy-v1")
context = fixture.tls_context(directory, "control", version)
other = fixture.tls_context(directory, "control", version) if mode == "no-resumption" else context

def emit(value):
    print(json.dumps(value), flush=True)

def listen(port=0):
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", port))
    listener.listen(1)
    listener.settimeout(8)
    return listener

control_listener = listen()
data_listener = None
for port in range(50000, 50101):
    try:
        data_listener = listen(port)
        break
    except OSError:
        pass
if data_listener is None:
    raise RuntimeError("no_fixture_port")
emit({"event": "ready", "port": control_listener.getsockname()[1]})
stored = b""
owned = None

def line(stream):
    value = bytearray()
    while len(value) < 1024:
        byte = stream.recv(1)
        if not byte:
            raise EOFError()
        value += byte
        if value.endswith(b"\r\n"):
            return bytes(value[:-2])
    raise ValueError("command_limit")

for operation in range(2 if mode in ("verify", "corrupt", "oversize", "short") else 1):
    result = {"event": "result", "commands": [], "data_resumed": False,
              "bytes": 0, "sha256": None, "owned_name": False, "close_notify": False,
              "completed226": False, "outcome": "stopped"}
    control = data = raw = None
    try:
        raw, address = control_listener.accept()
        assert address[0] == "127.0.0.1"
        raw.settimeout(8)
        control = context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
        if mode == "stall-greeting":
            time.sleep(3)
            continue
        control.sendall(b"220 Synthetic transfer fixture\r\n")
        for expected, response in ((b"USER bblp", b"331 Test password required"),
                                   (b"PASS TESTONLY", b"230 Test login accepted"),
                                   (b"PBSZ 0", b"200 Protected buffer"),
                                   (b"PROT P", b"200 Private data"),
                                   (b"TYPE I", b"200 Image representation"),
                                   (b"EPSV", b"229 Entering Extended Passive Mode (|||" + str(port).encode() + b"|)")):
            command = line(control)
            result["commands"].append(command.split(b" ")[0].decode("ascii"))
            assert command == expected
            if mode == "auth-refuse" and command.startswith(b"PASS"):
                control.sendall(b"530 Test refusal\r\n")
                raise EOFError()
            if mode == "bad-epsv" and command == b"EPSV":
                response = b"229 Entering Extended Passive Mode (|||22|)"
            control.sendall(response + b"\r\n")
        command = line(control)
        verb, name = command.split(b" ", 1)
        result["commands"].append(verb.decode("ascii"))
        assert verb == (b"STOR" if operation == 0 else b"RETR")
        result["owned_name"] = re.fullmatch(rb"native-[a-f0-9-]{36}\.gcode\.3mf", name) is not None
        assert result["owned_name"]
        if operation == 0:
            owned = name
        else:
            assert name == owned
        raw_data, address = data_listener.accept()
        assert address[0] == "127.0.0.1"
        raw_data.settimeout(8)
        control.sendall(b"150 Opening protected data\r\n")
        data = other.wrap_socket(raw_data, server_side=True, suppress_ragged_eofs=False)
        result["data_resumed"] = data.session_reused
        assert data.session_reused
        if mode == "stall-upload":
            time.sleep(3)
            continue
        if operation == 0:
            chunks = []
            while True:
                chunk = data.recv(65536)
                if not chunk:
                    result["close_notify"] = True
                    break
                chunks.append(chunk)
                result["bytes"] += len(chunk)
                assert result["bytes"] <= 32 * 1024 * 1024
                if mode == "drop-data":
                    data.close()
                    raise EOFError()
            stored = b"".join(chunks)
            result["sha256"] = hashlib.sha256(stored).hexdigest()
        else:
            payload = stored
            if mode == "corrupt":
                payload = bytes([stored[0] ^ 1]) + stored[1:]
            elif mode == "oversize":
                payload += b"x"
            elif mode == "short":
                payload = payload[:-1]
            data.sendall(payload)
            result["bytes"] = len(payload)
        raw = data.unwrap()
        result["close_notify"] = True
        raw.close()
        data = None
        if mode == "no226":
            time.sleep(3)
            continue
        control.sendall(b"451 Synthetic storage failure\r\n" if mode == "negative-final" else b"226 Transfer complete\r\n")
        result["completed226"] = mode != "negative-final"
        if mode != "negative-final":
            assert line(control) == b"QUIT"
            result["commands"].append("QUIT")
        result["outcome"] = "finished"
    except (OSError, ssl.SSLError, EOFError, ValueError, AssertionError):
        pass
    finally:
        for stream in (data, control, raw):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        emit(result)
control_listener.close()
data_listener.close()
