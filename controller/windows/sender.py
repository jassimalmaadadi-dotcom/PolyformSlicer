"""Single-operation Windows printer sender using paired MQTT and protected FTPS."""
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout
import ftplib
import hashlib
import json
import os
from pathlib import Path
import queue
import re
import secrets
import socket
import threading
import time
import uuid

from controller.server.lan_print import (LARGE_TRANSFER_HELPER_VERSION, RACK_MODELS, H2C_PRODUCT_HELPER_VERSION,
                                         H2C_PRODUCT, H2C_CODES, h2c_nozzle_type, RACK_TRAYS)
from controller.server.native_server import A1_MODELS, a1_version_model, h2c_version, h2c_topology, firmware_blocks_print
from controller.server.printer_storage import MAX_BYTES, MAX_ENTRIES, component, path_components

from .printer import ReportIdleTimeout
from .artifacts import open_private_file, verify_immutable
from .ftps import FTPFailure, PrinterFTPS


IDLE = {"IDLE", "FINISH", "FAILED"}
EXTERNAL_SLOTS = {"254", "255"}
LIST_LIMIT = 1 << 20
MUTATIONS = {"store_file", "delete"}
UNSUPPORTED = {"500", "501", "502", "504"}
NO_MODEL_CHECK = object()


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


def fields(command, filename, sequence, *, a1_task_id=None):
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
    if a1_task_id is not None:
        data.update(url="ftp://" + filename, project_id=a1_task_id, task_id=a1_task_id, subtask_id=a1_task_id)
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


def h2c_tool_types(report, review):
    """Wire position 16..31 can represent installed tool 0 only via the current tar_id."""
    try:
        nozzle = report["device"]["nozzle"]
        target = unsigned(nozzle["tar_id"]) if "tar_id" in nozzle else None
        if target is not None and not 16 <= target <= 31:
            return None
        wires, seen = {}, set()
        for tool in nozzle["info"]:
            actual = unsigned(tool["id"])
            if actual in seen or actual not in (0, 1) and not 16 <= actual <= 31:
                return None
            seen.add(actual)
            if tool.get("type") == "N/A" and float(tool["diameter"]) == 0:
                continue
            wire = target if actual == 0 and target is not None else actual
            if wire in wires:
                return None
            wires[wire] = (actual, tool.get("type"))
        result = []
        for tool in review["tools"]:
            actual, kind = wires[tool["id"]]
            if (not h2c_nozzle_type(kind) or actual != tool.get("actual_id", tool["id"])
                    or kind != tool.get("nozzle_type", kind)):
                return None
            result.append(kind)
        return result
    except (AttributeError, KeyError, TypeError, ValueError, OverflowError):
        return None


def feed_matches(report, review, model):
    """Compare the bound review to one new full report from this command socket."""
    try:
        product = review.get("schema_version") == 2
        if product:
            if (model is not None or "printer_type" in review or review.get("product_name") != H2C_PRODUCT
                    or not h2c_topology(report)):
                return False
        elif ("product_name" in review or model != review["printer_type"] or
                report.get("printer_type", model if model in A1_MODELS else None) != model):
            return False
        def unique(items, wanted):
            matching = [item for item in items if unsigned(item["id"]) == wanted]
            if len(matching) != 1:
                raise ValueError("ambiguous_id")
            return matching[0]
        dual = product or model.startswith(("O1D", "O1C", "O1E", "N6"))
        for feed in review["feeds"]:
            unit_id, slot = feed["ams_id"], feed["slot_id"]
            if unit_id in (254, 255):
                # A holder ID alone does not bind an external spool to one
                # of two tools. Match Prepare and the Mac helper here.
                if dual:
                    return False
                holders = report.get("vir_slot", report.get("vt_tray"))
                holders = [holders] if type(holders) is dict else holders
                if len(holders) != 1:
                    return False
                tray = unique(holders, unit_id)
            else:
                ams = report["ams"]
                unit = unique(ams["ams"], unit_id)
                tray = unique(unit["tray"], slot)
                if unit_id < 4:
                    unit_bit, bit = unit_id, unit_id * 4 + slot
                elif 128 <= unit_id < 136 and slot == 0:
                    unit_bit, bit = 4 + unit_id - 128, 16 + unit_id - 128
                elif 16 <= unit_id < 32:
                    unit_bit, bit = 12, 24 + slot
                else:
                    return False
                if (not unsigned(ams["ams_exist_bits"], hex_text=True) & (1 << unit_bit)
                        or not unsigned(ams["tray_exist_bits"], hex_text=True) & (1 << bit)):
                    return False
                if "info" in unit:
                    info = unsigned(unit["info"], hex_text=True)
                    if (info >> 8) & 15 != feed["physical"]:
                        return False
                    if product and not (unit_id < 4 and info & 15 in (1, 2, 3) or
                                        128 <= unit_id < 136 and info & 15 == 4):
                        return False
                elif dual:
                    return False
                if "#" + tray["tray_color"].removeprefix("#").upper() != feed["color"]:
                    return False
            if tray["tray_type"] != feed["material"]:
                return False
        device = report.get("device", {})
        for tool in review["tools"]:
            if "nozzle" in device:
                nozzle = unique(device["nozzle"]["info"], tool.get("actual_id", tool["id"]))
                if unsigned(nozzle["stat"]) & 7:
                    return False
                diameter = nozzle["diameter"]
            elif len(review["tools"]) == 1 and tool["id"] == 0 and not dual:
                diameter = report["nozzle_diameter"]
            else:
                return False
            if type(diameter) is bool or float(diameter) * 1000 != tool["diameter_um"]:
                return False
    except (AttributeError, IndexError, KeyError, OverflowError, TypeError, ValueError):
        return False
    return True


def unsigned(value, *, hex_text=False):
    if not hex_text and type(value) is int and 0 <= value < 2**64:
        return value
    digits = r"[0-9a-fA-F]{1,16}" if hex_text else r"[0-9]{1,20}"
    if type(value) is str and re.fullmatch(digits, value):
        number = int(value, 16 if hex_text else 10)
        if number < 2**64:
            return number
    raise ValueError("invalid_rack_report")


def rack_matches(report, review):
    """Verify each reviewed feed against one full idle tool-rack report."""
    model = review["printer_model"]
    if RACK_MODELS.get(report.get("printer_type")) != model:
        return False
    tray_base, capacity = RACK_TRAYS[model]
    h3c = model == "Bambu Lab H3C"
    holder_type, ams_type, ams_bit = (2, 6, 13) if h3c else (4, 7, 14)
    try:
        device, ams = report["device"], report["ams"]
        holder, extruder, rack = device["holder"], device["extruder"], device["nozzle"]
        flags = unsigned(holder["info2"])
        connected, exists = unsigned(rack["hc"]), unsigned(rack["exist"])
        attached = unsigned(ams["ams_exist_bits"], hex_text=True)
        present = unsigned(ams["tray_exist_bits"], hex_text=True)
        if (unsigned(holder["stat"]) != 0 or flags & 30 != holder_type or
                unsigned(extruder["state"]) & 15 != 1 or len(extruder["info"]) != 1 or
                unsigned(extruder["info"][0]["id"]) != 0 or unsigned(rack["state"]) & 255 != 0 or
                len(rack["info"]) > capacity + 1 or not attached & (1 << ams_bit)):
            return False
        stations = [unit for unit in ams["ams"] if unsigned(unit["info"], hex_text=True) & 15 == ams_type]
        if len(stations) != 1:
            return False
        station = stations[0]
        station_id, wiring = unsigned(station["id"]), unsigned(station["info"], hex_text=True)
        if not 32 <= station_id <= 63 or (wiring >> 8) & 15 not in (0, 14) or len(station["tray"]) > capacity:
            return False
        trays = {unsigned(tray["id"]): tray for tray in station["tray"]}
        if len(trays) != len(station["tray"]) or any(slot >= capacity for slot in trays):
            return False
        hotends, positions = {}, set()
        for nozzle in rack["info"]:
            position = unsigned(nozzle["id"])
            if (position != 0 and not 16 <= position < 16 + capacity) or position in positions:
                return False
            positions.add(position)
            if not exists & (1 << position):
                if position >= 16 and nozzle.get("addr_id") is not None:
                    address = unsigned(nozzle["addr_id"])
                    if address < capacity and connected & (1 << address):
                        return False
                continue
            address = unsigned(nozzle["addr_id"])
            if address >= capacity or address in hotends or position not in (0, 16 + address):
                return False
            hotends[address] = nozzle
        for feed in review["feeds"]:
            slot = feed["slot_id"]
            if (feed["ams_id"] != station_id or not flags & (1 << (5 + slot)) or
                    not present & (1 << (tray_base + slot))):
                return False
            tray, nozzle = trays[slot], hotends[slot]
            status, nozzle_type = unsigned(nozzle["stat"]), nozzle["type"]
            flow = ({"S": 0, "A": 0, "X": 0, "H": 1, "E": 1}.get(nozzle_type[1])
                    if type(nozzle_type) is str and len(nozzle_type) >= 4 else None)
            engagement = (status >> 6) & 7
            if (status & 7 or engagement not in ((0, 2) if h3c else (2,)) or
                    status & 0x1e0 and unsigned(nozzle["snow"]) != ((station_id << 8) | slot) or
                    float(nozzle["diameter"]) * 1000 != feed["nozzle_diameter_um"] or flow != feed["nozzle_flow"] or
                    tray["tray_type"] != feed["material"] or
                    "#" + tray["tray_color"].removeprefix("#").upper() != feed["color"] or
                    tray.get("tray_info_idx", "") != feed["filament_id"] or tray.get("setting_id", "") != feed["preset_id"]):
                return False
    except (AttributeError, IndexError, KeyError, OverflowError, TypeError, ValueError):
        return False
    return True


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

    def __init__(self, selected, anchors, artifacts, *, model_fence, print_model, rack_model=None, printer_api=None, ftp_type=PrinterFTPS,
                 immutable=verify_immutable, new_file=open_private_file):
        if printer_api is None:
            from . import printer as printer_api
        self.printer, self.anchors, self.artifacts = dict(selected), anchors, Path(artifacts).resolve(strict=True)
        self.api, self.model_fence, self.ftp_type = printer_api, model_fence, ftp_type
        self.print_model = print_model
        self.rack_model = rack_model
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
        version = H2C_PRODUCT_HELPER_VERSION if self.rack_model is not None else LARGE_TRANSFER_HELPER_VERSION
        return {"version": version, "state": self.helper_state()}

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

    def _require_model(self, rack_review=None, *, a1_project=False):
        if rack_review is None:
            allowed = self.model_fence(a1_project=a1_project) is None
        else:
            serial = hashlib.sha256(self.printer["serial"].encode()).hexdigest()
            allowed = (self.rack_model is not None and self.rack_model() == rack_review["printer_model"] and
                       serial == rack_review["printer_serial_sha256"])
        if self.stopped.is_set() or not allowed:
            raise SendFailure("printer_identity_unavailable")

    def _read_report(self, client, match, *, seconds, fresh_only=False, category="print", expected_model=NO_MODEL_CHECK):
        deadline = time.monotonic() + seconds
        while not self.stopped.is_set():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            options = {"fresh_only": True} if fresh_only else {}
            raw = self.api.receive_report(client, self.printer["serial"], timeout=remaining, **options)
            if raw is None:
                continue
            value = json.loads(raw, object_pairs_hook=strict_pairs)
            if type(value) is not dict:
                continue
            status = value.get("print")
            if (expected_model is not NO_MODEL_CHECK and type(status) is dict and
                    status.get("command") == "push_status" and firmware_blocks_print(status)):
                raise SendFailure("printer_identity_unavailable")
            if expected_model == H2C_PRODUCT:
                info = value.get("info")
                if (type(info) is dict and info.get("command") == "get_version"
                        and (not h2c_version(info) or "print" in value)):
                    raise SendFailure("printer_identity_unavailable")
                if type(status) is dict and status.get("command") == "push_status" and "printer_type" in status:
                    raise SendFailure("printer_identity_unavailable")
            elif expected_model is not NO_MODEL_CHECK:
                self._check_report_model(value.get("print"), expected_model)
            report = value.get(category)
            if isinstance(report, dict) and match(report):
                return report
        raise SendFailure("printer_status_stale")

    @staticmethod
    def _check_report_model(report, expected):
        if (type(report) is not dict or report.get("command") != "push_status" or "result" in report or
                type(report.get("msg", 0)) is not int or report.get("msg", 0) not in (0, 1) or
                "printer_type" not in report):
            return
        observed = report["printer_type"]
        if (type(observed) is not str or not observed or
                (expected is not None or observed in A1_MODELS or observed in RACK_MODELS) and observed != expected):
            raise SendFailure("printer_identity_unavailable")

    def _idle(self, client, *, expected_model=NO_MODEL_CHECK):
        self.api.request_status(client, self.printer["serial"], self._sequence())
        report = self._read_report(client, lambda r: r.get("command") == "push_status" and
                                   type(r.get("msg", 0)) is int and r.get("msg", 0) == 0 and
                                   "result" not in r and type(r.get("gcode_state")) is str,
                                   seconds=5, fresh_only=True, expected_model=expected_model)
        if report["gcode_state"].upper() not in IDLE:
            raise SendFailure("printer_busy")
        return report

    def _print_ready(self, client, model, slots, rack_review, feed_review=None, *, bound_types=None):
        product = feed_review is not None and feed_review.get("schema_version") == 2
        if product:
            if model is not None or self.listener._feed_blocked(feed_review):
                raise SendFailure("printer_identity_unavailable")
            sequence = self._sequence()
            self.api.request_version(client, self.printer["serial"], sequence)
            self._read_report(client, lambda r: h2c_version(r) and
                              type(r.get("sequence_id")) in (str, int) and str(r["sequence_id"]) == str(sequence),
                              seconds=5, fresh_only=True, category="info", expected_model=H2C_PRODUCT)
            version_at = time.monotonic()
        report = self._idle(client, expected_model=H2C_PRODUCT if product else model)
        if model in A1_MODELS and "printer_type" not in report:
            sequence = self._sequence()
            self.api.request_version(client, self.printer["serial"], sequence)
            # A1 releases can omit the reply sequence or use 0. Require a
            # fresh packet from this authenticated, dedicated command socket.
            info = self._read_report(client, lambda r: r.get("command") == "get_version" and
                                     str(r.get("sequence_id", "0")) in ("0", str(sequence)),
                                     seconds=5, fresh_only=True, category="info", expected_model=model)
            if a1_version_model(info)[0] != model:
                raise SendFailure("printer_identity_unavailable")
            report = self._idle(client, expected_model=model)
        if feed_review is not None and not feed_matches(report, feed_review, model):
            raise SendFailure("feed_review_changed")
        if feed_review is not None and (product or model in H2C_CODES):
            observed = h2c_tool_types(report, feed_review)
            if not observed or bound_types is not None and observed != bound_types:
                raise SendFailure("feed_review_changed")
        if rack_review is None:
            problem = mapping_problem(report, slots)
            if problem:
                raise SendFailure(problem)
        elif not rack_matches(report, rack_review):
            raise SendFailure("rack_review_changed")
        self._require_model(rack_review, a1_project=True)
        if self.print_model() != model or product and (self.listener._feed_blocked(feed_review)
                                                       or not 0 <= time.monotonic() - version_at < 5):
            raise SendFailure("printer_identity_unavailable")
        return report

    @staticmethod
    def _sequence():
        return 1 + secrets.randbelow(2_000_000_000)

    def _publish(self, client, data):
        topic = self.api.wire_string("device/" + self.printer["serial"] + "/request")
        client.sendall(self.api.packet(0x30, topic + self.api.canonical({"print": data})))

    def _reply(self, client, sequence, command):
        return self._read_report(client, lambda r: r.get("command") == command and
                                 str(r.get("sequence_id")) == str(sequence), seconds=20, fresh_only=True)

    @staticmethod
    def _a1_start_state(report, task_id):
        kind, received = report.get("msg", 0), report.get("subtask_id")
        if (report.get("command") != "push_status" or "result" in report or
                type(kind) is not int or kind not in (0, 1) or
                type(received) not in (str, int) or str(received) != task_id):
            return None
        state = report.get("gcode_state")
        return {"PREPARE": "preparing", "SLICING": "preparing", "RUNNING": "printing",
                "FINISH": "completed", "PAUSE": "attention", "FAILED": "attention"}.get(state.upper()) if type(state) is str else None

    def _artifact(self, command):
        path = Path(command["artifact_path"])
        if path.parent != self.artifacts or not path.name.endswith(".3mf"):
            raise SendFailure("artifact_changed")
        return self.immutable(path, command["artifact_sha256"], command["artifact_byte_count"])

    def _ftps(self, client):
        context, _ = self.api.trust_context(self.anchors)
        return self.ftp_type(self.printer["host"], self.printer["serial"], context,
                             client.getpeercert(binary_form=True), cancelled=self.stopped.is_set)

    def _require_owner(self, command):
        if "job_id" in command:
            allowed = self.listener.operation_authorized(command["job_id"])
        else:
            allowed = self.storage_listener.operation_authorized(command["operation_id"])
        if not allowed:
            raise SendFailure("printer_identity_unavailable")

    def _transfer(self, client, ftp, work, *, expected_model=NO_MODEL_CHECK):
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
                        self._read_report(client, lambda r: r.get("command") == "push_status",
                                          seconds=5, fresh_only=True, expected_model=expected_model)
                    except (OSError, ValueError, EOFError):
                        # Let the executor finish cancelling the FTPS operation
                        # before dropping the job fence. Never authorize a send.
                        ftp.aborted.set()
                        raise SendFailure("connection_closed") from None

    def _upload(self, client, command, report_progress, rack_review=None, *, a1_project=False):
        ftp = self._ftps(client)
        filename = "native-" + str(uuid.uuid4()) + ".gcode.3mf"
        def upload():
            with self._artifact(command) as source, ftp.connect_printer(self.printer["access_code"]):
                ftp.require_absent(filename)
                self._require_model(rack_review, a1_project=a1_project)
                self._require_owner(command)
                ftp.upload(filename, source, command["artifact_byte_count"], report_progress)
            return filename

        expected = NO_MODEL_CHECK
        if a1_project:
            review = command["project"].get("feed_review")
            expected = H2C_PRODUCT if review and review["schema_version"] == 2 else self.print_model()
        return self._transfer(client, ftp, upload, expected_model=expected)

    @staticmethod
    def _error_code(error, fallback):
        return error.code if isinstance(error, (FTPFailure, SendFailure)) else fallback

    @staticmethod
    def _print_failure(error, stage):
        # The mobile and Mac paths share bounded, non-identifying upload
        # codes. Do not surface a raw control reply, host name or filename.
        if stage != "upload" or isinstance(error, SendFailure):
            return WindowsPrinterTransport._error_code(error, "printer_unreachable")
        if isinstance(error, FTPFailure):
            return "upload_" + error.code
        if isinstance(error, ftplib.Error):
            reply = str(error)[:3]
            if reply == "530":
                return "authentication_rejected"
            if reply in {"500", "501", "502", "504", "522"}:
                return "upload_protocol_rejected"
            return "upload_remote_rejected"
        if isinstance(error, TimeoutError):
            return "upload_timeout"
        if isinstance(error, (EOFError, ConnectionError)):
            return "upload_connection_failed"
        return "upload_failed"

    def _print(self, command):
        identifier = command["job_id"]
        rack_review = command["project"].get("rack_review")
        feed_review = command["project"].get("feed_review")
        stage, published, accepted = "preflight", False, False
        try:
            self._require_model(rack_review, a1_project=True)
            model = self.print_model()
            if feed_review is not None and (
                    feed_review["printer_serial_sha256"] != hashlib.sha256(self.printer["serial"].encode()).hexdigest()
                    or feed_review["artifact_sha256"] != command["artifact_sha256"]
                    or feed_review["plate_index"] != command["plate_index"]):
                raise SendFailure("feed_review_changed")
            bound_version_model = command["project"].get("a1_version_printer_type")
            if bound_version_model is not None and bound_version_model != model:
                raise SendFailure("printer_identity_unavailable")
            with self.api.mqtt_session(self.printer, self.anchors) as client:
                with self.lock:
                    self.client = client
                slots = command["project"]["mapping"]["ams_mapping2"]
                first = self._print_ready(client, model, slots, rack_review, feed_review)
                # Legacy coded H2C reviews lack packed flow. Bind what this
                # session actually saw before upload and refuse any change.
                bound_types = h2c_tool_types(first, feed_review) if feed_review and model in H2C_CODES else None
                stage = "upload"
                filename = self._upload(client, command, lambda count: self._event(
                    "upload_progress", job_id=identifier, confirmed_bytes=count), rack_review, a1_project=True)
                stage = "command"
                self._print_ready(client, model, slots, rack_review, feed_review, bound_types=bound_types)
                token, go = secrets.token_hex(24), threading.Event()
                with self.lock:
                    self.pending = identifier, token, go
                self._event("ready", job_id=identifier, token=token, printer_file=filename, report_age_ms=0)
                if not go.wait(10):
                    raise SendFailure("go_expired")
                fresh = self._print_ready(client, model, slots, rack_review, feed_review, bound_types=bound_types)
                sequence = self._sequence()
                a1_task_id = None
                if model in A1_MODELS:
                    a1_task_id = str(int.from_bytes(uuid.UUID(identifier).bytes[:4], "big") % (2**31 - 1) + 1)
                    if str(fresh.get("subtask_id")) == a1_task_id:
                        raise SendFailure("task_id_in_use")
                self._require_owner(command)
                # Once handed to the socket, even a send exception is unknown.
                published = True
                self._publish(client, fields(command, filename, str(sequence), a1_task_id=a1_task_id))
                if a1_task_id is None:
                    reply = self._reply(client, sequence, "project_file")
                    start_state = None
                else:
                    self.api.request_status(client, self.printer["serial"], self._sequence())
                    reply = self._read_report(client, lambda r: (
                        r.get("command") == "project_file" and str(r.get("sequence_id")) == str(sequence)
                        or self._a1_start_state(r, a1_task_id) is not None), seconds=20, fresh_only=True)
                    start_state = self._a1_start_state(reply, a1_task_id)
                code = reply.get("err_code", 0) if start_state is None else 0
                if type(code) is str and code.lstrip("-").isascii() and code.lstrip("-").isdecimal() and len(code) < 12:
                    code = int(code)
                result = reply.get("result", "")
                result = result.lower() if type(result) is str else ""
                accepted = start_state is not None or result == "success" and type(code) is int and code == 0
                refused = result in {"fail", "failed"} or type(code) is int and code != 0
                self._event("result", job_id=identifier, outcome="sent" if accepted else "refused" if refused else "unknown",
                            err_code=code if type(code) is int else 0)
                if accepted:
                    if a1_task_id is None:
                        self._watch(client, identifier, filename.split(".")[0], fresh)
                    else:
                        self._watch_a1(client, identifier, a1_task_id, start_state)
        except (OSError, ValueError, EOFError, ftplib.Error) as error:
            if accepted:
                self._event("watch", job_id=identifier, state="unconfirmed")
            elif published:
                self._event("result", job_id=identifier, outcome="unknown", err_code=0)
            else:
                self._event("not_sent", job_id=identifier, stage=stage,
                            code=self._print_failure(error, stage))

    def _watch_a1(self, client, identifier, task_id, state):
        deadline = time.monotonic() + 25 * 60
        preparing = False
        while not self.stopped.is_set():
            if state in {"printing", "completed", "attention"}:
                self._event("watch", job_id=identifier, state=state)
                return
            if state == "preparing" and not preparing:
                self._event("watch", job_id=identifier, state="preparing")
                preparing = True
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            self.api.request_status(client, self.printer["serial"], self._sequence())
            report = self._poll_watch(client, lambda r: self._a1_start_state(r, task_id) is not None, remaining)
            if report is None:
                continue
            state = self._a1_start_state(report, task_id)
            if state == "preparing":
                self.stopped.wait(2)
        self._event("watch", job_id=identifier, state="unconfirmed")

    def _poll_watch(self, client, match, remaining):
        # Only silence between complete packets can be retried. A partial
        # frame, disconnection or malformed response remains unconfirmed.
        try:
            return self._read_report(client, match, seconds=min(15, remaining), fresh_only=True)
        except ReportIdleTimeout:
            return None
        except SendFailure as failure:
            if failure.code != "printer_status_stale":
                raise
            return None

    def _watch(self, client, identifier, marker, baseline):
        deadline = time.monotonic() + 25 * 60
        while time.monotonic() < deadline and not self.stopped.is_set():
            self.api.request_status(client, self.printer["serial"], self._sequence())
            report = self._poll_watch(client, lambda r: r.get("command") == "push_status" and "result" not in r,
                                      deadline - time.monotonic())
            if report is None:
                continue
            filename, state = report.get("gcode_file"), report.get("gcode_state")
            if isinstance(filename, str) and marker in filename and isinstance(state, str):
                changed = state.upper() != baseline["gcode_state"].upper()
                error = report.get("print_error")
                if (changed and state.upper() in {"PAUSE", "FAILED"} or
                        type(error) is int and error != 0 and error != baseline.get("print_error", 0)):
                    self._event("watch", job_id=identifier, state="attention")
                    return
                if changed and state.upper() in {"RUNNING", "FINISH"}:
                    self._event("watch", job_id=identifier, state="printing" if state.upper() == "RUNNING" else "completed")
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
                            self._require_owner(command)
                            mutation_started = True
                            ftp.delete(path)
                            result = dict(sha256=digest.hexdigest(), size=count)
                self._event("storage_result", operation_id=identifier, outcome="completed", result=result)
        except (OSError, ValueError, EOFError, ftplib.Error) as error:
            self._event("storage_result", operation_id=identifier,
                        outcome="uncertain" if mutation_started else "failed",
                        error=self._error_code(error, "storage_failed"))
