"""Single-operation Windows printer sender using paired MQTT and protected FTPS."""
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout
import ftplib
import hashlib
import json
import os
from pathlib import Path
import queue
import secrets
import socket
import threading
import time
import uuid

from controller.server.lan_print import LARGE_TRANSFER_HELPER_VERSION
from controller.server.printer_storage import MAX_BYTES, MAX_ENTRIES, component, path_components

from .artifacts import open_private_file, verify_immutable
from .ftps import FTPFailure, PrinterFTPS


IDLE = {"IDLE", "FINISH", "FAILED"}
EXTERNAL_SLOTS = {"254", "255"}
LIST_LIMIT = 1 << 20
MUTATIONS = {"store_file", "delete"}
UNSUPPORTED = {"500", "501", "502", "504"}


class SendFailure(OSError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def strict_pairs(values):
    result = {}
    for key, value in values:
        if key in result:
            raise ValueError("repeated_printer_field")
        result[key] = value
    return result


def fields(command, filename, sequence):
    project = command["project"]
    options, mapping = project["options"], project["mapping"]
    data = dict(command="project_file", sequence_id=sequence, param=f'Metadata/plate_{command["plate_index"]}.gcode',
                url="ftp:///" + filename, file=filename, subtask_name=project["task_name"],
                project_id="0", profile_id="0", task_id="0", subtask_id="0", bed_type="auto",
                bed_leveling=options["bed_leveling"] == 1, flow_cali=options["flow_calibration"] == 1,
                vibration_cali=False, layer_inspect=True, timelapse=options["timelapse"],
                use_ams=options["use_ams"], ams_mapping=mapping["ams_mapping"],
                ams_mapping2=mapping["ams_mapping2"], auto_bed_leveling=options["bed_leveling"],
                extrude_cali_flag=options["flow_calibration"], extrude_cali_manual_mode=0,
                nozzle_offset_cali=options["nozzle_offset_calibration"], cfg="0")
    if mapping.get("nozzle_mapping"):
        data["nozzle_mapping"] = mapping["nozzle_mapping"]
    return data


def records(value):
    if isinstance(value, dict):
        return [value]
    return [item for item in value if isinstance(item, dict)] if isinstance(value, list) else []


def mapping_problem(report, slots):
    ams = report.get("ams")
    units = {str(unit.get("id")): unit for unit in records(ams.get("ams"))} if isinstance(ams, dict) else {}
    external = records(report["vir_slot"] if "vir_slot" in report else report.get("vt_tray"))
    used = False
    for slot in slots:
        unit, position = str(slot["ams_id"]), str(slot["slot_id"])
        if unit == position == "255":
            continue
        used = True
        if unit in EXTERNAL_SLOTS:
            candidates, target = external, unit
        else:
            if unit not in units:
                return "mapped_ams_missing"
            candidates, target = records(units[unit].get("tray")), position
        if not any(str(tray.get("id")) == target and isinstance(tray.get("tray_type"), str) and
                   tray["tray_type"] for tray in candidates):
            return "mapped_slot_empty"
    return None if used else "no_mapped_filament"


def storage_path(parts):
    return "/" + "/".join(path_components(parts))


def entries_from_listing(data, mode):
    entries, names, skipped = [], set(), 0
    for line in data.decode("utf-8", errors="replace").splitlines():
        kind, size = "unknown", None
        if mode == "mlsd":
            facts, _, name = line.partition(" ")
            values = dict(part.lower().split("=", 1) for part in facts.split(";") if "=" in part)
            tag = values.get("type")
            if tag in {"cdir", "pdir"}:
                continue
            kind = {"file": "file", "dir": "directory"}.get(tag, "unknown")
            raw = values.get("size", "")
            if kind == "file" and raw.isascii() and raw.isdecimal() and len(raw) < 19:
                size = int(raw)
        elif mode == "list":
            fields = line.split(maxsplit=8)
            if len(fields) != 9 or fields[0][:1] not in ("d", "-") or not fields[4].isascii() or not fields[4].isdecimal():
                skipped += 1
                continue
            kind, name = ("directory" if fields[0][0] == "d" else "file"), fields[8]
            if kind == "file" and len(fields[4]) < 19:
                size = int(fields[4])
        else:
            name = line
        if ("\ufffd" in name or not component(name) or name in names or len(entries) >= MAX_ENTRIES):
            skipped += 1
            continue
        names.add(name)
        entries.append(dict(name=name, kind=kind, size=size, modified_ms=None))
    return entries, skipped


class WindowsPrinterTransport:
    """PrinterLink protocol for a selected LAN printer. Exactly one operation at a time."""

    def __init__(self, selected, anchors, artifacts, *, model_fence, printer_api=None, ftp_type=PrinterFTPS,
                 immutable=verify_immutable, new_file=open_private_file):
        if printer_api is None:
            from . import printer as printer_api
        self.printer, self.anchors, self.artifacts = dict(selected), anchors, Path(artifacts).resolve(strict=True)
        self.api, self.model_fence, self.ftp_type = printer_api, model_fence, ftp_type
        self.immutable, self.new_file = immutable, new_file
        self.listener = self.storage_listener = None
        self.lock = threading.RLock()
        self.queue = queue.Queue(maxsize=1)
        self.stopped = threading.Event()
        self.thread = None
        self.active, self.pending, self.client = False, None, None
        self.generation = 1

    def start(self):
        if self.thread is not None:
            raise ValueError("printer_link_already_started")
        self.thread = threading.Thread(target=self._run, name="printer-file-operations", daemon=True)
        self.thread.start()

    def shutdown(self):
        self.stopped.set()
        with self.lock:
            if self.pending:
                self.pending[2].set()
            client = self.client
        if client is not None:
            try:
                client.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        if self.thread is not None and self.thread.is_alive():
            self.thread.join()
        return True

    def helper_state(self):
        return "ready" if self.thread is not None and self.thread.is_alive() and not self.stopped.is_set() else "unavailable"

    def ready_generation(self):
        with self.lock:
            return self.generation if not self.active and self.helper_state() == "ready" else None

    def snapshot(self):
        return {"version": LARGE_TRANSFER_HELPER_VERSION, "state": self.helper_state()}

    def send(self, command, *, generation):
        with self.lock:
            if generation != self.generation or self.helper_state() != "ready":
                return False
            if command["cmd"] == "send":
                if (self.pending and command["job_id"] == self.pending[0]
                        and secrets.compare_digest(command["token"], self.pending[1])
                        and not self.pending[2].is_set()):
                    self.pending[2].set()
                    return True
                return False
            if self.active:
                return False
            self.active = True
            self.queue.put_nowait(command)
            return True

    def _event(self, name, **data):
        listener = self.storage_listener if name == "storage_result" else self.listener
        listener.handle_event({"event": name, **data}, self.generation)

    def _run(self):
        try:
            while not self.stopped.is_set():
                try:
                    command = self.queue.get(timeout=0.2)
                except queue.Empty:
                    continue
                try:
                    if command["cmd"] == "storage":
                        self._storage(command)
                    elif command["cmd"] == "nozzle_mapping":
                        self._mapping(command)
                    else:
                        self._print(command)
                finally:
                    with self.lock:
                        self.active, self.pending, self.client = False, None, None
        finally:
            self.stopped.set()
            self.listener.helper_stopped(self.generation)
            self.storage_listener.helper_stopped(self.generation)

    def _require_model(self):
        if self.stopped.is_set() or self.model_fence() is not None:
            raise SendFailure("printer_identity_unavailable")

    def _read_report(self, client, match, *, seconds):
        deadline = time.monotonic() + seconds
        while not self.stopped.is_set():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            raw = self.api.receive_report(client, self.printer["serial"], timeout=remaining)
            if raw is None:
                continue
            value = json.loads(raw, object_pairs_hook=strict_pairs)
            report = value.get("print") if isinstance(value, dict) else None
            if isinstance(report, dict) and match(report):
                return report
        raise SendFailure("printer_status_stale")

    def _idle(self, client):
        self.api.request_status(client, self.printer["serial"], self._sequence())
        report = self._read_report(client, lambda r: r.get("command") == "push_status" and
                                   type(r.get("msg", 0)) is int and r.get("msg", 0) == 0 and
                                   "result" not in r and type(r.get("gcode_state")) is str, seconds=5)
        if report["gcode_state"].upper() not in IDLE:
            raise SendFailure("printer_busy")
        return report

    @staticmethod
    def _sequence():
        return 1 + secrets.randbelow(2_000_000_000)

    def _publish(self, client, data):
        topic = self.api.wire_string("device/" + self.printer["serial"] + "/request")
        client.sendall(self.api.packet(0x30, topic + self.api.canonical({"print": data})))

    def _reply(self, client, sequence, command):
        return self._read_report(client, lambda r: r.get("command") == command and
                                 str(r.get("sequence_id")) == str(sequence), seconds=20)

    def _artifact(self, command):
        path = Path(command["artifact_path"])
        if path.parent != self.artifacts or not path.name.endswith(".3mf"):
            raise SendFailure("artifact_changed")
        return self.immutable(path, command["artifact_sha256"], command["artifact_byte_count"])

    def _ftps(self, client):
        context, _ = self.api.trust_context(self.anchors)
        return self.ftp_type(self.printer["host"], self.printer["serial"], context,
                             client.getpeercert(binary_form=True), cancelled=self.stopped.is_set)

    def _transfer(self, client, ftp, work):
        # Preserve the very same authenticated MQTT connection through long
        # FTPS operations. A dead control session can never authorize a print.
        with ThreadPoolExecutor(max_workers=1) as worker:
            result = worker.submit(work)
            while True:
                try:
                    return result.result(timeout=8)
                except FutureTimeout:
                    if result.done():
                        return result.result()
                    if self.stopped.is_set():
                        ftp.aborted.set()
                        raise SendFailure("cancelled")
                    try:
                        self.api.request_status(client, self.printer["serial"], self._sequence())
                        self._read_report(client, lambda r: r.get("command") == "push_status", seconds=5)
                    except (OSError, ValueError, EOFError):
                        # Let the executor finish cancelling the FTPS operation
                        # before dropping the job fence. Never authorize a send.
                        ftp.aborted.set()
                        raise SendFailure("connection_closed") from None

    def _upload(self, client, command, report_progress):
        ftp = self._ftps(client)
        filename = "native-" + str(uuid.uuid4()) + ".gcode.3mf"
        def upload():
            with self._artifact(command) as source, ftp.connect_printer(self.printer["access_code"]):
                ftp.require_absent(filename)
                self._require_model()
                ftp.upload(filename, source, command["artifact_byte_count"], report_progress)
            return filename

        return self._transfer(client, ftp, upload)

    @staticmethod
    def _error_code(error, fallback):
        return error.code if isinstance(error, (FTPFailure, SendFailure)) else fallback

    def _print(self, command):
        identifier = command["job_id"]
        stage, published, accepted = "preflight", False, False
        try:
            self._require_model()
            with self.api.mqtt_session(self.printer, self.anchors) as client:
                with self.lock:
                    self.client = client
                slots = command["project"]["mapping"]["ams_mapping2"]
                problem = mapping_problem(self._idle(client), slots)
                if problem:
                    raise SendFailure(problem)
                stage = "upload"
                filename = self._upload(client, command, lambda count: self._event(
                    "upload_progress", job_id=identifier, confirmed_bytes=count))
                stage = "command"
                fresh = self._idle(client)
                problem = mapping_problem(fresh, slots)
                if problem:
                    raise SendFailure(problem)
                token, go = secrets.token_hex(24), threading.Event()
                with self.lock:
                    self.pending = identifier, token, go
                self._event("ready", job_id=identifier, token=token, printer_file=filename, report_age_ms=0)
                if not go.wait(10):
                    raise SendFailure("go_expired")
                fresh = self._idle(client)
                problem = mapping_problem(fresh, slots)
                if problem:
                    raise SendFailure(problem)
                self._require_model()
                sequence = self._sequence()
                # Once handed to the socket, even a send exception is unknown.
                published = True
                self._publish(client, fields(command, filename, str(sequence)))
                reply = self._reply(client, sequence, "project_file")
                code = reply.get("err_code", 0)
                if type(code) is str and code.lstrip("-").isascii() and code.lstrip("-").isdecimal() and len(code) < 12:
                    code = int(code)
                result = reply.get("result", "")
                result = result.lower() if type(result) is str else ""
                accepted = result == "success" and type(code) is int and code == 0
                refused = result in {"fail", "failed"} or type(code) is int and code != 0
                self._event("result", job_id=identifier, outcome="sent" if accepted else "refused" if refused else "unknown",
                            err_code=code if type(code) is int else 0)
                if accepted:
                    self._watch(client, identifier, filename.split(".")[0], fresh)
        except (OSError, ValueError, EOFError, ftplib.Error) as error:
            if accepted:
                self._event("watch", job_id=identifier, state="unconfirmed")
            elif published:
                self._event("result", job_id=identifier, outcome="unknown", err_code=0)
            else:
                self._event("not_sent", job_id=identifier, stage=stage,
                            code=self._error_code(error, "upload_failed" if stage == "upload" else "printer_unreachable"))

    def _watch(self, client, identifier, marker, baseline):
        deadline = time.monotonic() + 25 * 60
        while time.monotonic() < deadline and not self.stopped.is_set():
            self.api.request_status(client, self.printer["serial"], self._sequence())
            report = self._read_report(client, lambda r: r.get("command") == "push_status" and "result" not in r,
                                       seconds=15)
            filename, state = report.get("gcode_file"), report.get("gcode_state")
            if isinstance(filename, str) and marker in filename and isinstance(state, str):
                changed = state.upper() != baseline["gcode_state"].upper()
                error = report.get("print_error")
                if (changed and state.upper() in {"PAUSE", "FAILED"} or
                        type(error) is int and error != 0 and error != baseline.get("print_error", 0)):
                    self._event("watch", job_id=identifier, state="attention")
                    return
                if changed and state.upper() in {"RUNNING", "FINISH"}:
                    self._event("watch", job_id=identifier, state="printing")
                    return
                if state.upper() == "PREPARE":
                    self._event("watch", job_id=identifier, state="preparing")
            self.stopped.wait(2)
        self._event("watch", job_id=identifier, state="unconfirmed")

    def _mapping(self, command):
        identifier = command["request_id"]
        try:
            with self.api.mqtt_session(self.printer, self.anchors) as client:
                with self.lock:
                    self.client = client
                self._idle(client)
                sequence = str(self._sequence())
                body = {**command["body"], "command": "get_auto_nozzle_mapping", "sequence_id": sequence}
                self._publish(client, body)
                reply = self._reply(client, sequence, "get_auto_nozzle_mapping")
                self._event("nozzle_mapping", request_id=identifier, reply=reply)
        except (OSError, ValueError, EOFError):
            self._event("error", request_id=identifier, code="mapping_unavailable")

    def _list(self, client, parts):
        for mode in ("mlsd", "list", "nlst"):
            ftp = self._ftps(client)
            with ftp.connect_printer(self.printer["access_code"]):
                payload = bytearray()
                command = mode.upper() + (" " + storage_path(parts) if parts else "")
                try:
                    self._transfer(client, ftp, lambda: ftp.receive(command, payload.extend, maximum=LIST_LIMIT))
                except ftplib.error_perm as error:
                    if str(error)[:3] not in UNSUPPORTED:
                        raise
                    continue
                entries, skipped = entries_from_listing(payload, mode)
                return {"directory": parts, "entries": entries, "mode": mode, "skipped_lines": skipped}
        raise SendFailure("storage_listing_unavailable")

    def _download(self, client, command, ftp, path, expected):
        destination = Path(command["destination"])
        if destination.parent != self.artifacts or not destination.name.startswith("storage-download-"):
            raise SendFailure("storage_destination_changed")
        descriptor = self.new_file(destination, write=True, create=True)
        digest = hashlib.sha256()
        with os.fdopen(descriptor, "wb") as content:
            def consume(block):
                content.write(block)
                digest.update(block)
            count = self._transfer(client, ftp, lambda: ftp.receive("RETR " + path, consume, maximum=expected))
            if count != expected:
                raise SendFailure("storage_entry_changed")
            content.flush()
            os.fsync(content.fileno())
        return dict(sha256=digest.hexdigest(), size=count)

    def _storage(self, command):
        identifier, kind = command["operation_id"], command["kind"]
        mutation_started = False
        try:
            if kind in MUTATIONS:
                self._require_model()
            with self.api.mqtt_session(self.printer, self.anchors) as client:
                with self.lock:
                    self.client = client
                self._idle(client)
                if kind == "list":
                    result = self._list(client, command["path_components"])
                elif kind == "store_file":
                    self._require_model()
                    mutation_started = True
                    result = {"filename": self._upload(client, command, lambda _: None)}
                else:
                    ftp = self._ftps(client)
                    entry = command["entry"]
                    path = storage_path(entry["path_components"])
                    expected = entry["size"]
                    if type(expected) is not int or not 0 <= expected <= MAX_BYTES:
                        raise SendFailure("storage_entry_changed")
                    with ftp.connect_printer(self.printer["access_code"]):
                        if ftp.content_size(path) != expected:
                            raise SendFailure("storage_entry_changed")
                        if kind == "download":
                            result = self._download(client, command, ftp, path, expected)
                        else:
                            digest = hashlib.sha256()
                            count = self._transfer(client, ftp, lambda: ftp.receive("RETR " + path, digest.update, maximum=expected))
                            if count != command["expected_byte_count"] or digest.hexdigest() != command["expected_sha256"]:
                                raise SendFailure("storage_entry_changed")
                            self._idle(client)
                            self._require_model()
                            mutation_started = True
                            ftp.delete(path)
                            result = dict(sha256=digest.hexdigest(), size=count)
                self._event("storage_result", operation_id=identifier, outcome="completed", result=result)
        except (OSError, ValueError, EOFError, ftplib.Error) as error:
            self._event("storage_result", operation_id=identifier,
                        outcome="uncertain" if mutation_started else "failed",
                        error=self._error_code(error, "storage_failed"))
