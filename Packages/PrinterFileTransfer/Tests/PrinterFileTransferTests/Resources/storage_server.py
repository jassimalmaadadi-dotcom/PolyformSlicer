#!/usr/bin/env python3
"""Bounded loopback storage fixture. Ephemeral test CA/credentials only; never a printer.

Serves `sessions` control sessions (one per client operation), each emitting a
JSON result line with the commands and arguments it received. Listing data,
file bytes and refusals depend on `mode`; nothing here reads or writes outside
the private temporary directory given by the test.
"""
import importlib.util
import json
import pathlib
import socket
import ssl
import sys
import time

helper, directory, version, mode, sessions = sys.argv[1:]
sessions = int(sessions)
spec = importlib.util.spec_from_file_location("audited_fixture", helper)
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
directory = pathlib.Path(directory)
fixture.identities(directory, v1=mode in ("legacy-v1", "legacy-v1-replaced"))
context = fixture.tls_context(directory, "replacement" if mode == "legacy-v1-replaced" else "control", version)
other = fixture.tls_context(directory, "control", version) if mode == "no-resumption" else context

FILE = bytes((i * 31 + 7) % 251 for i in range(300_123))

MLSD = (
    "type=cdir;modify=20261018101500; .\r\n"
    "type=pdir;modify=20261018101500; ..\r\n"
    "type=dir;modify=20261017080000; timelapse\r\n"
    "Type=File;Size=1234567;Modify=20261018093000.123; Benchy.gcode.3mf\r\n"
    "type=file;size=42;modify=20261016120000; notes with spaces.txt\r\n"
    "type=file;size=10;modify=20261016120000; ../escape.3mf\r\n"
    "type=file;size=10;modify=20261016120000; ..\r\n"
    "type=OS.unix=slink:/etc;modify=20261016120000; link\r\n"
    "type=file;size=5;modify=20261016120000; ü-file.3mf\r\n"
    "type=file;size=5;modify=20261016120000; bad\u0001name.3mf\r\n"
    "type=file;size=5;modify=20261016120000; spoof‮gpj.3mf\r\n"
    "garbage-without-facts\r\n"
    "type=file;size=-3;modify=20261016120000; negative.3mf\r\n"
).encode("utf-8")

LIST = (
    "total 12\r\n"
    "drwxr-xr-x    2 0        0            4096 Oct 17 08:00 timelapse\r\n"
    "-rw-r--r--    1 0        0         1234567 Oct 18 09:30 Benchy.gcode.3mf\r\n"
    "-rw-r--r--    1 0        0              42 Jan  2  2025 notes with spaces.txt\r\n"
    "lrwxrwxrwx    1 0        0               4 Oct 16 12:00 usb -> /mnt\r\n"
    "-rw-r--r--    1 0        0              10 Oct 16 12:00 ../escape.3mf\r\n"
    "this is not a listing line\r\n"
).encode("utf-8")

NLST = b"timelapse\r\nBenchy.gcode.3mf\r\nsub/inner.3mf\r\n..\r\n"


def emit(value):
    print(json.dumps(value), flush=True)


def listen(port=0):
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", port))
    listener.listen(2)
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


def line(stream):
    value = bytearray()
    while len(value) < 4096:
        byte = stream.recv(1)
        if not byte:
            raise EOFError()
        value += byte
        if value.endswith(b"\r\n"):
            return bytes(value[:-2])
    raise ValueError("command_limit")


def unsupported(verb):
    if mode in ("list-unix", "list-dos") and verb == "MLSD":
        return True
    if mode == "nlst" and verb in ("MLSD", "LIST"):
        return True
    if mode == "none" and verb in ("MLSD", "LIST", "NLST"):
        return True
    return False


def listing(verb, argument):
    if mode == "list-dos":
        return (b"10-17-26  08:00AM       <DIR>          timelapse\r\n"
                b"10-18-2026  09:30PM            1234567 Benchy.gcode.3mf\r\n"
                b"10-18-26  12:00PM                  5 two  spaces.3mf\r\n")
    if verb == "MLSD" and mode == "mlsd-sub":
        return b"type=file;size=99;modify=20261017080000; video_1.mp4\r\n"
    if mode == "mlsd-large":
        return b"x" * (2 * 1024 * 1024 + 16)
    if mode == "mlsd-empty":
        return b""
    return {"MLSD": MLSD, "LIST": LIST, "NLST": NLST}[verb]


for index in range(sessions):
    result = {"event": "result", "commands": [], "arguments": [], "data_resumed": False, "bytes": 0}
    control = data = raw = raw_data = None
    try:
        raw, address = control_listener.accept()
        assert address[0] == "127.0.0.1"
        raw.settimeout(8)
        control = context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
        control.sendall(b"220 Synthetic storage fixture\r\n")
        while True:
            command = line(control)
            verb, _, argument = command.partition(b" ")
            verb = verb.decode("ascii")
            argument = argument.decode("utf-8", "replace")
            result["commands"].append(verb)
            result["arguments"].append(argument)
            if verb == "USER":
                control.sendall(b"331 Test password required\r\n")
            elif verb == "PASS":
                control.sendall(b"230 Test login accepted\r\n" if argument == "TESTONLY" else b"530 Test refusal\r\n")
            elif verb in ("PBSZ", "PROT", "TYPE"):
                control.sendall(b"200 OK\r\n")
            elif verb == "EPSV":
                control.sendall(b"229 Entering Extended Passive Mode (|||" + str(port).encode() + b"|)\r\n")
                raw_data, data_address = data_listener.accept()
                assert data_address[0] == "127.0.0.1"
                raw_data.settimeout(8)
            elif verb in ("MLSD", "LIST", "NLST", "RETR"):
                if verb != "RETR" and unsupported(verb):
                    control.sendall(b"500 Command not understood\r\n")
                    continue
                if mode == "missing" or (verb == "RETR" and mode == "retr-refused"):
                    control.sendall(b"550 No such file or directory\r\n")
                    continue
                if verb == "RETR":
                    payload = FILE
                    if mode == "download-short":
                        payload = FILE[:-1]
                    elif mode == "download-unbounded":
                        payload = FILE + FILE
                else:
                    payload = listing(verb, argument)
                if mode == "mlsd-coalesced":
                    # 150 and 226 in one TLS record: the client must queue the 226.
                    control.sendall(b"150 Opening data\r\n226 Transfer complete\r\n")
                else:
                    control.sendall(b"150 Opening data (\xc3\xbc)\r\n")
                data = other.wrap_socket(raw_data, server_side=True, suppress_ragged_eofs=False)
                result["data_resumed"] = data.session_reused
                assert data.session_reused
                try:
                    data.sendall(payload)
                    result["bytes"] = len(payload)
                    unwrapped = data.unwrap()
                    unwrapped.close()
                except (OSError, ssl.SSLError):
                    pass
                data = raw_data = None
                if mode != "mlsd-coalesced":
                    control.sendall(b"226 Transfer complete\r\n")
            elif verb == "SIZE":
                if mode in ("download-nosize", "download-unbounded"):
                    control.sendall(b"502 SIZE not implemented\r\n")
                elif mode == "download-oversize":
                    control.sendall(b"213 9999999999\r\n")
                elif mode == "retr-refused":
                    control.sendall(b"550 No such file\r\n")
                else:
                    control.sendall(b"213 " + str(len(FILE)).encode() + b"\r\n")
            elif verb == "DELE":
                if mode == "delete-refused":
                    control.sendall(b"550 Permission denied\r\n")
                elif mode == "delete-silent":
                    time.sleep(3)
                    break
                else:
                    control.sendall(b"250 Delete operation successful\r\n")
            elif verb == "QUIT":
                control.sendall(b"221 Goodbye\r\n")
                break
            else:
                control.sendall(b"502 Not implemented\r\n")
    except (OSError, ssl.SSLError, EOFError, ValueError, AssertionError):
        pass
    finally:
        for stream in (data, raw_data, control, raw):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        emit(result)
control_listener.close()
data_listener.close()
