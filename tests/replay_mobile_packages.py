"""Replay generated iPad stock-cube submissions through a local Companion tree.

Run the StudioPackageModelTests stock-catalog case on a simulator, then use
xcresulttool export attachments. Pass that directory and, optionally, the
root of a local extracted Windows package. Run with Python 3.13 and the
Windows tests' cryptography dependency on a POSIX host. Use --mac-output
for STUDIO_TEST_STOCK_REPLAY. No network or printer is required.
"""
import argparse
from contextlib import ExitStack
import hashlib
import io
import json
import os
from pathlib import Path
import socket
import sys
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
MODELS = ("N1", "N2S", "N9", "C11", "C12", "N7", "BL-P001", "BL-P002", "C13",
          "N6", "O1S", "O1D", "O1E", "O1C2", "N10", "N11")
SYNTHETIC_SERIAL = "01P00A000000001"  # StudioPackageModelTests
SERIAL_HASH = hashlib.sha256(SYNTHETIC_SERIAL.encode()).hexdigest()


def inputs(folder):
    result = {}
    for test in json.loads((folder / "manifest.json").read_text()):
        if "testAllBundledPrinterModelsSliceWithExactStockPackageIdentity" not in test["testIdentifier"]:
            continue
        for attachment in test["attachments"]:
            path = (folder / attachment["exportedFileName"]).resolve(strict=True)
            if path.parent != folder or path.stat().st_size > 16 << 20:
                raise ValueError("Invalid file in stock fixture")
            for kind in ("archive", "request"):
                for code in MODELS:
                    name = f"stock-{kind}-{code}"
                    if attachment["suggestedHumanReadableName"].split("_", 1)[0].split(".", 1)[0] == name:
                        if (kind, code) in result:
                            raise ValueError("Duplicate stock fixture " + name)
                        result[kind, code] = path
    if len(result) != len(MODELS) * 2:
        raise ValueError(f"Expected two attachments for each stock model, got {len(result)}")
    return result


def open_file(path, *, create=False, write=False, **_):
    flags = os.O_RDWR if write else os.O_RDONLY
    if create:
        flags |= os.O_CREAT | os.O_EXCL
    return os.open(path, flags | os.O_NOFOLLOW, 0o600)


def publish(temporary, target, *_):
    temporary.chmod(0o400)
    os.link(temporary, target)
    temporary.unlink()


def printer_fixture(fixtures, code):
    if code in ("N10", "N11"):
        status = fixtures.rack_report(code == "N10", station=32 if code == "N10" else 33)
    else:
        status = dict(nozzle_diameter="0.4", vt_tray=dict(id="255", tray_type="PLA"))
        if code in ("N6", "O1D", "O1E", "O1C2"):
            status = dict(ams=dict(ams_exist_bits="1", tray_exist_bits="1", ams=[
                dict(id="0", info="103", tray=[dict(id="0", tray_type="PLA", tray_color="EBEBEBFF")])]))
            status["device"] = dict(nozzle=dict(info=[
                dict(id=0, diameter=0.6, stat=0), dict(id=1, diameter=0.4, stat=0)]))
    a1 = code in ("N1", "N2S")
    return fixtures.FixturePrinter(model=code, status_updates=[status],
                                   drop_reply=a1, a1_status="matching" if a1 else None)


def replay(case, code, request, archive, fixtures, artifacts, mac_output):
    from controller.server.lan_print import validate_request

    # Validate the unmodified app request before binding to this fresh host.
    validate_request(request)
    review = request.get("feed_review") or request["rack_review"]
    case.assertEqual(review["printer_serial_sha256"], SERIAL_HASH)
    case.assertEqual(len(archive), request["artifact_byte_count"])
    case.assertEqual(hashlib.sha256(archive).hexdigest(), request["artifact_sha256"])
    service = case.service
    # Remove the default 100-byte stub. Use actual upload, ZIP admission,
    # database lookup and immutable rehash with only POSIX file primitives.
    del service.lan_print_artifact
    args = (service, request["artifact_id"], request["artifact_sha256"], len(archive))
    _, created = artifacts.upload_artifact(*args, io.BytesIO(archive))
    case.assertTrue(created)
    _, created = artifacts.upload_artifact(*args, io.BytesIO(archive))
    case.assertFalse(created)
    printer = printer_fixture(fixtures, code)
    with case.model_reports(model=code):
        transport = case.fixture_sender(printer, rack_worker=True)
        transport.immutable = artifacts.verify_immutable
        # Capture the shared controller's real request to the desktop helper.
        starts = []
        send = transport.send

        def remember(command, *, generation):
            if command["cmd"] == "start":
                starts.append({**command, "artifact_path": ""})
            return send(command, generation=generation)

        transport.send = remember
        with case.attach(transport):
            path = "/v1/lan-prints"
            case.assertEqual(case.call("POST", path, request)[0], 409)
            request.update(controller_id=service.controller_id, session_id=service.session_id)
            if "feed_review" in request:
                case.assertEqual(case.call("POST", path, request)[0], 409)
                review["subscription_id"] = service._native_model_sink.session
            case.assertFalse(printer.frames)
            case.assertEqual(case.call("POST", path, request)[0], 202)
            receipt = case.wait_for(path + "/" + request["job_id"], "job", {"printing", "uncertain", "failed"})
            case.assertEqual(receipt["state"], "printing", (code, receipt.get("error")))
            case.assertEqual(case.call("POST", path, request)[0], 200)
            case.assertEqual(len(printer.frames), 1)
            case.assertEqual(len(printer.files), 2)
            frame = printer.frames[0]
            case.assertEqual(frame["param"], "Metadata/plate_1.gcode")
            for key in ("ams_mapping", "ams_mapping2"):
                case.assertEqual(frame[key], request["mapping"][key])
            case.assertEqual(printer.files["/" + frame["file"]], archive)
            case.assertEqual(len(starts), 1)
            if mac_output:
                (mac_output / (code + ".3mf")).write_bytes(archive)
                (mac_output / (code + ".json")).write_text(json.dumps(dict(
                    start=starts[0], serial=SYNTHETIC_SERIAL, status=printer.status_update)))
            print(code, "verified upload, one simulated start and duplicate suppression", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("attachments", type=Path)
    parser.add_argument("--host-root", type=Path, default=ROOT)
    parser.add_argument("--mac-output", type=Path, help="New folder for the offline Mac helper test")
    options = parser.parse_args()
    files = inputs(options.attachments.resolve(strict=True))
    if options.mac_output:
        options.mac_output.mkdir(mode=0o700)
    host = options.host_root.resolve(strict=True)
    sys.path[:0] = [str(host), str(ROOT / "controller/windows/tests")]
    import test_jobs as fixtures
    from controller.windows import artifacts, sender
    from controller.server import lan_print

    for module in (artifacts, sender, lan_print):
        if not Path(module.__file__).resolve().is_relative_to(host):
            raise RuntimeError("Controller code came from another checkout")
    with ExitStack() as stack:
        stack.enter_context(patch.object(socket.socket, "connect", side_effect=AssertionError("offline only")))
        stack.enter_context(patch.dict(fixtures.SELECTED, serial=SYNTHETIC_SERIAL))
        stack.enter_context(patch.object(fixtures, "SERIAL_HASH", SERIAL_HASH))
        stack.enter_context(patch.object(artifacts, "file_info", lambda path: Path(path).lstat()))
        stack.enter_context(patch.object(artifacts, "open_private_file", open_file))
        stack.enter_context(patch.object(artifacts, "publish_immutable", publish))
        for code in MODELS:
            case = fixtures.JobRoutesTests()
            try:
                case.setUp()
                replay(case, code, json.loads(files["request", code].read_bytes()),
                       files["archive", code].read_bytes(), fixtures, artifacts, options.mac_output)
            finally:
                case.doCleanups()


if __name__ == "__main__":
    main()
