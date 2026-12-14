"""Disposable simulator-only HTTPS fixture for StudioCompanionScopeLoopbackTests.

From the project root, with Python 3.13 and controller/requirements-offline-test.txt:

    python -B tests/companion_scope_loopback.py --env /private/tmp/scope.json --seconds 300

Use a new path. Inject all four options from that JSON as EnvironmentVariables
on the StudioModelTests target in a disposable copy of the simulator .xctestrun,
then run xcodebuild test-without-building -xctestrun <copy> -destination
'platform=iOS Simulator,id=<UDID>' -only-testing:StudioModelTests/StudioCompanionScopeLoopbackTests.
Keep the copy next to its original for relative bundle paths. Delete the copy
afterward. Ctrl-C, SIGTERM or timeout stops the fixture and removes its JSON.
No real settings, credentials, printer network calls or relay are used.
"""
import argparse
import base64
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import signal
import ssl
import sys
import tempfile
import threading
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from controller import further_printers as fleet
from controller.server import native_server as native
from controller.server.http_server import ControllerHTTPServer
from controller.server.supervised_server import start_lan_print
from controller.server.tests.test_printer_contexts import PRIMARY, SECOND, Helper, Monitor, uid
from controller.windows.host import new_identity

CONTENT = b"synthetic scope bytes"


class FixtureHelper(Helper):
    def send(self, command, *, generation):
        if (self.serial != SECOND["serial"] or command["cmd"] != "storage"
                or command["kind"] not in ("list", "download")):
            return False
        super().send(command, generation=generation)
        if command["kind"] == "list":
            result = dict(directory=[], mode="mlsd", skipped_lines=0, entries=[
                dict(name="scope.gcode.3mf", kind="file", size=len(CONTENT), modified_ms=1800000000000)])
        else:
            output = self.root / ("storage-download-" + command["operation_id"] + ".bin")
            if Path(command["destination"]) != output:
                return False
            with os.fdopen(os.open(output, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as stream:
                stream.write(CONTENT)
            result = dict(size=len(CONTENT), sha256=hashlib.sha256(CONTENT).hexdigest())
        self.storage(command, result)
        return True


def serve(env, seconds):
    stopped = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stopped.set())
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="scope-tls-"))).resolve()
        identity = new_identity()  # ephemeral self-signed leaf with the loopback IP SAN
        cert, key = root / "fixture.pem", root / "fixture-key.pem"
        cert.write_text(identity["certificate"])
        key.write_text(identity["key"])
        service = native.NativeControllerService(root / "state", identity["controller_id"])
        stack.callback(service.close)
        store = fleet.FileStore(root / fleet.NAME, b"loopback-only")
        service.configure_fleet(store, PRIMARY["serial"], PRIMARY["host"], PRIMARY["name"])
        fleet._write_private_json(root / "print-printers.json", dict(
            schema_version=1, scope=store.scope, printers=[dict(SECOND, credential_revision=uid())]))
        stack.enter_context(patch("controller.server.supervised_server.PrinterLink", FixtureHelper))
        stack.enter_context(patch.object(native, "NativeReports", Monitor))
        worker = dict(expectedPrinterSerial=PRIMARY["serial"], reports={"host": PRIMARY["host"]},
                      lan_print={"enabled": True})
        jobs, primary = start_lan_print(service, worker)
        stack.callback(jobs.close)
        stack.callback(service.printer_storage.close)
        stack.callback(primary.shutdown)
        contexts = native.start_printer_contexts(service, root, worker)
        stack.callback(contexts.close)
        server = ControllerHTTPServer(("127.0.0.1", 0), service, identity["token"], cert, key)
        stack.callback(server.server_close)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        thread.start()
        stack.callback(thread.join, 2)
        stack.callback(server.shutdown)
        values = dict(STUDIO_SCOPE_PORT=str(server.server_port), STUDIO_SCOPE_TOKEN=identity["token"],
                      STUDIO_SCOPE_PIN=identity["certificate_pin"],
                      STUDIO_SCOPE_CERT=base64.b64encode(ssl.PEM_cert_to_DER_cert(identity["certificate"])).decode())
        with os.fdopen(os.open(env, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
            json.dump(values, stream)
        def cleanup():
            if env.exists() and env.read_text() == json.dumps(values):
                env.unlink()
        stack.callback(cleanup)
        print(f"Ready on loopback port {server.server_port}, fixture environment at {env}", flush=True)
        stopped.wait(seconds)
        if primary.lines:
            raise AssertionError("A secondary operation reached the primary printer")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--env", required=True, type=Path)
    parser.add_argument("--seconds", default=300, type=int)
    args = parser.parse_args()
    if not 1 <= args.seconds <= 1800:
        parser.error("Choose a lifetime from 1 to 1800 seconds")
    serve(args.env, args.seconds)
