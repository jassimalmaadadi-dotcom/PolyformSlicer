#!/usr/bin/env python3
"""Qualify representative offline composition for every selectable pinned BBL machine.

Runs the existing StudioHost only: catalog, settings_schema, profiles, config.
No build, slicing, printer/network action, or upstream/app/core mutation. A fresh
output directory is required. This does not qualify all filament combinations,
all settings, slicing, device UI, or physical printing.
"""
import argparse
import collections
import datetime as dt
import hashlib
import json
import math
from pathlib import Path
import queue
import re
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
PIN = "56a57d00a591360cf41bf21383915ee5bf357be5"
ALLOWED_COMMANDS = {"catalog", "settings_schema", "profiles", "config"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def save(path, value):
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n")


def tree_manifest(root):
    files = {path.relative_to(root).as_posix(): digest(path) for path in sorted(root.rglob("*")) if path.is_file()}
    aggregate = hashlib.sha256()
    for name, checksum in sorted(files.items()):
        aggregate.update((name + "\0" + checksum + "\n").encode())
    return {"root": str(root), "files_sha256": files, "file_count": len(files), "tree_sha256": aggregate.hexdigest(),
            "tree_digest_method": "SHA256 of sorted relative POSIX path + NUL + lowercase file SHA256 + newline"}


def string_vector(raw):
    """Pinned Config.cpp unescape_strings_cstyle, including quoted semicolons."""
    result, index = [], 0
    while index < len(raw):
        while index < len(raw) and raw[index] in " \t":
            index += 1
        if index == len(raw):
            break
        value = []
        if raw[index] == '"':
            index += 1
            while index < len(raw) and raw[index] != '"':
                char = raw[index]
                if char == "\\":
                    index += 1
                    require(index < len(raw), "Trailing escape in string vector")
                    char = {"n": "\n", "r": "\r"}.get(raw[index], raw[index])
                value.append(char)
                index += 1
            require(index < len(raw), "Unterminated string-vector quote")
            index += 1
        else:
            start = index
            while index < len(raw) and raw[index] != ";":
                index += 1
            value = list(raw[start:index])
        result.append("".join(value))
        while index < len(raw) and raw[index] in " \t":
            index += 1
        if index == len(raw):
            break
        require(raw[index] == ";", "Invalid string-vector separator")
        index += 1
        if index == len(raw):
            result.append("")
    return result


class HostFailure(RuntimeError):
    pass


class Host:
    def __init__(self, binary, resources, output, timeout):
        self.binary, self.resources, self.output, self.timeout = binary, resources, output, timeout
        self.process = None
        self.generation = 0
        self.transcript = (output / "commands.ndjson").open("w")

    def start(self):
        self.generation += 1
        self.lines = queue.Queue()
        self.stderr = (self.output / ("host-%03d.stderr.log" % self.generation)).open("wb")
        self.noise = (self.output / ("host-%03d.stdout-noise.log" % self.generation)).open("wb")
        workspace = self.output / ("workspace-%03d" % self.generation)
        self.process = subprocess.Popen([str(self.binary), str(self.resources), str(workspace)],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr)
        self.reader = threading.Thread(target=self.read_stdout, args=(self.process, self.lines, self.noise), daemon=True)
        self.reader.start()

    @staticmethod
    def read_stdout(process, lines, noise):
        try:
            while True:
                line = process.stdout.readline(8 * 1024 * 1024 + 1)
                if not line:
                    lines.put(HostFailure("StudioHost closed stdout"))
                    break
                if len(line) > 8 * 1024 * 1024:
                    lines.put(HostFailure("StudioHost exceeded the bounded response size"))
                    break
                try:
                    response = json.loads(line)
                except (ValueError, UnicodeDecodeError):
                    noise.write(line)
                    noise.flush()
                    continue
                if isinstance(response, dict) and "success" in response:
                    lines.put((response, hashlib.sha256(line).hexdigest()))
                else:
                    noise.write(line)
                    noise.flush()
        except Exception as error:
            lines.put(HostFailure(str(error)))

    def command(self, request):
        require(request["command"] in ALLOWED_COMMANDS, "Disallowed command in offline qualifier")
        if self.process is None:
            self.start()
        started = time.monotonic()
        try:
            self.process.stdin.write((json.dumps(request, allow_nan=False) + "\n").encode())
            self.process.stdin.flush()
            result = self.lines.get(timeout=self.timeout)
            if isinstance(result, Exception):
                raise result
            response, checksum = result
            self.transcript.write(json.dumps({"host_generation": self.generation, "request": request,
                                              "response_line_sha256": checksum, "success": response.get("success"),
                                              "error": response.get("error"), "elapsed_seconds": round(time.monotonic() - started, 6)}) + "\n")
            self.transcript.flush()
            if not response.get("success"):
                raise ValueError(response.get("error", "StudioHost rejected command"))
            require(response.get("command") == request["command"] and response.get("source_commit") == PIN,
                    "Host response command/source pin mismatch")
            return response
        except (queue.Empty, BrokenPipeError, HostFailure) as error:
            self.stop()
            raise HostFailure("Host command failed or exceeded %.1fs deadline: %s" % (self.timeout, error)) from error

    def stop(self):
        if self.process is None:
            return
        self.process.stdin.close()
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=3)
        self.reader.join(timeout=1)
        self.stderr.close()
        self.noise.close()
        self.process = None

    def close(self):
        self.stop()
        self.transcript.close()


def source_inventory(resources):
    profile_root = resources / "profiles"
    vendor = json.loads((profile_root / "BBL.json").read_text())
    tables = {}
    for domain in ("machine", "process", "filament"):
        entries = {}
        for row in vendor[domain + "_list"]:
            path = profile_root / "BBL" / row["sub_path"]
            item = json.loads(path.read_text())
            require(item["name"] == row["name"] and item["name"] not in entries, "Profile manifest name mismatch/duplicate")
            entries[item["name"]] = item
        tables[domain] = entries
    machines = {name: row for name, row in tables["machine"].items() if str(row.get("instantiation", "false")).lower() == "true"}
    require(len(machines) == 56 and len(vendor["machine_model_list"]) == 14, "Pinned selectable machine/model inventory changed")

    def inherited(domain, name, key):
        visited = set()
        while name:
            require(name not in visited and name in tables[domain], "Unknown or cyclic inherited profile: " + name)
            visited.add(name)
            row = tables[domain][name]
            if key in row:
                return row[key]
            name = row.get("inherits", "")
        return None

    pla = {name for name in tables["filament"] if inherited("filament", name, "filament_type") == ["PLA"]}
    machines = {name: {**row, "expected_geometry": {key: inherited("machine", name, key)
                                                   for key in ("printable_area", "printable_height")}}
                for name, row in machines.items()}
    return machines, vendor["machine_model_list"], pla


def check_composition(machine, selection, profile, config, schema, expected_geometry):
    require(profile["composer"] == "Slic3r::PresetBundle::full_config(true)" and profile["source_revision"] == PIN,
            "Unexpected composition contract")
    for key, field in (("printer_settings_id", "printer"), ("print_settings_id", "process")):
        require(config[key] == selection[field] and profile[field]["name"] == selection[field], "Composed identity changed: " + key)
    require(string_vector(config["filament_settings_id"]) == selection["filaments"], "Ordered filament identity changed")
    require([row["name"] for row in profile["filaments"]] == selection["filaments"], "Metadata filament identity changed")
    require(string_vector(config["filament_type"]) == ["PLA"], "Composed representative filament is not PLA")
    require(config["printer_model"] == machine["printer_model"], "Composed printer model changed")
    diameters = [float(value) for value in config["nozzle_diameter"].split(",")]
    require(diameters == machine["nozzle_diameters"] and all(math.isfinite(value) and value > 0 for value in diameters),
            "Composed nozzle dimensions changed or are invalid")
    card = profile["cardinalities"]
    require(card["materials"] == card["filament_variants"] == card["raw_filament_shrink"] == card["raw_filament_bridge_speed"] == 1,
            "Incorrect one-material cardinalities")
    require(card["nozzles"] == len(diameters), "Incorrect physical-nozzle cardinality")
    for domain, key in (("printer_variants", "printer_extruder_variant"), ("process_variants", "print_extruder_variant")):
        require(card[domain] == len(string_vector(config[key])) and card[domain] > 0, "Incorrect resolved variant extent: " + key)
    require(config["filament_map"] == config["filament_self_index"] == "1", "Unexpected material/extruder assignment")
    require(profile["selection"]["filament_map"] == [1] and len(profile["selection"]["filament_volume_map"]) == 1,
            "Missing resolved assignment metadata")
    numeric_types = {"float", "floats", "int", "ints", "percent", "percents", "float_or_percent", "floats_or_percents", "bool", "bools"}
    inspected_numeric, inspected_material = 0, 0
    for key, raw in config.items():
        require(key in schema and isinstance(raw, str), "Unknown/nonserialized effective option: " + key)
        definition = schema[key]
        if definition["type"] in numeric_types:
            # Empty optional printer vectors are valid on single-nozzle paths;
            # their applicability/extents remain the core validator's contract.
            tokens = [] if raw == "" and definition["type"] in ("floats", "ints", "percents", "floats_or_percents", "bools") else raw.split(",")
            for token in tokens:
                if token == "nil" and definition["nullable"]:
                    continue
                require(token != "", "Empty numeric value: " + key)
                require(math.isfinite(float(token.removesuffix("%"))), "Nonfinite numeric value: " + key)
                inspected_numeric += 1
        if definition["per_material"]:
            elements = string_vector(raw) if definition["type"] == "strings" else raw.split(",")
            require(len(elements) == 1, "Incorrect per-material cardinality: " + key)
            inspected_material += 1
    points = [[float(axis) for axis in point.split("x")] for point in config["printable_area"].split(",")]
    require(len(points) >= 3 and all(len(point) == 2 and all(math.isfinite(axis) for axis in point) for point in points), "Invalid bed polygon")
    require(isinstance(expected_geometry["printable_area"], list), "No explicit inherited source bed polygon")
    expected_points = [[float(axis) for axis in point.split("x")] for point in expected_geometry["printable_area"]]
    require(points == expected_points and float(config["printable_height"]) == float(expected_geometry["printable_height"]),
            "Composed printable geometry differs from selected machine's inherited source")
    area = abs(sum(points[index][0] * points[(index + 1) % len(points)][1] - points[(index + 1) % len(points)][0] * points[index][1]
                   for index in range(len(points)))) / 2
    dimensions = [max(point[axis] for point in points) - min(point[axis] for point in points) for axis in (0, 1)] + [float(config["printable_height"])]
    require(area > 0 and all(math.isfinite(value) and value > 0 for value in dimensions), "Nonpositive/nonfinite printable dimensions")
    require(float(config["layer_height"]) > 0, "Nonpositive layer height")
    return {"cardinalities": card, "nozzle_diameters_mm": diameters, "printable_bounds_mm": dimensions,
            "printable_polygon_area_mm2": area, "effective_options": len(config), "finite_numeric_entries": inspected_numeric,
            "printable_geometry_matches_inherited_machine_source": True,
            "per_material_options_checked": inspected_material, "core_validate_true_passed": True,
            "core_validation_basis": "ProfileCatalog::compose calls validate_cardinalities and config.validate(true) before profiles succeeds"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--host", type=Path, default=ROOT / "experiments/e0/build/oracle-291/StudioHost")
    parser.add_argument("--resources", type=Path, default=ROOT / "source/BambuStudio-02.09.01.70/resources")
    parser.add_argument("--build-receipt", type=Path, required=True)
    parser.add_argument("--command-timeout", type=float, default=45)
    parser.add_argument("--total-timeout", type=float, default=600)
    args = parser.parse_args()
    output, binary, resources, build_path = (path.resolve() for path in (args.output, args.host, args.resources, args.build_receipt))
    require(args.command_timeout > 0 and args.total_timeout > 0, "Deadlines must be positive")
    output.mkdir(parents=True, exist_ok=False)
    report = {"schema_version": 1, "success": False, "source_commit": PIN, "started_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
              "scope": "One representative compatible process and PLA material composed offline per selectable BBL machine preset",
              "limits": ["No slicing or physical printer operation", "No device-UI qualification", "Not all filament/process combinations or settings",
                         "One material mapped to the first physical extruder; other extruder assignments are outside this corpus"],
              "selection_policy": "Compatible processes with Standard in the name first, then casefold/name stable sort; first process with compatible source-resolved PLA; Generic PLA names first, then stable sort",
              "command_timeout_seconds": args.command_timeout, "total_timeout_seconds": args.total_timeout, "cases": []}
    host = None
    started = time.monotonic()
    try:
        source = ROOT / "source/BambuStudio-02.09.01.70"
        revision = subprocess.check_output(["git", "-C", str(source), "rev-parse", "HEAD"], text=True, timeout=15).strip()
        status = subprocess.check_output(["git", "-C", str(source), "status", "--porcelain"], text=True, timeout=15)
        require(revision == PIN and not status, "Pinned upstream source is not pristine")
        build = json.loads(build_path.read_text())
        require(build["success"] and build["platform"] == "macos" and build["source_commit"] == PIN, "Host build receipt is not qualified")
        core_hashes = {relative: digest(ROOT / "native" / relative) for relative in build["adapter_sources"]}
        require(core_hashes == build["adapter_sources"], "Current core sources differ from host build receipt")
        binary_before = digest(binary)
        report["provenance"] = {"host": str(binary), "host_sha256": binary_before, "build_receipt": str(build_path),
                                "build_receipt_sha256": digest(build_path), "source_status": status, "core_sources_sha256": core_hashes,
                                "qualifier_sha256": digest(Path(__file__).resolve()),
                                "binary_hash_basis": "Captured at run start/end; the supplied build receipt identifies current core source hashes"}
        manifest = tree_manifest(resources)
        save(output / "resources-manifest.json", manifest)
        report["provenance"]["resources"] = {key: value for key, value in manifest.items() if key != "files_sha256"}
        report["provenance"]["resources_manifest_sha256"] = digest(output / "resources-manifest.json")
        machines, models, pla_names = source_inventory(resources)
        host = Host(binary, resources, output, args.command_timeout)
        initial = host.command({"command": "catalog"})["catalog"]
        save(output / "catalog.json", initial)
        runtime_machines = {row["name"]: row for row in initial["printers"]}
        require(len(runtime_machines) == len(initial["printers"]) and set(runtime_machines) == set(machines),
                "Runtime selectable machines differ from source inventory: " + repr(sorted(set(runtime_machines) ^ set(machines))))
        require(initial["offline"] is True and initial["vendor"] == "BBL" and initial["source_revision"] == PIN, "Unexpected catalog source")
        schema = host.command({"command": "settings_schema"})["schema"]
        require(schema["version"] == 2, "Qualification requires runtime schema v2 cardinality metadata")
        save(output / "settings-schema.json", schema)
        definitions = {row["key"]: row for row in schema["definitions"]}
        report["inventory"] = {"machines": len(machines), "model_names": [row["name"] for row in models],
                               "runtime_processes": len(initial["processes"]), "runtime_filaments": len(initial["filaments"]),
                               "catalog_sha256": digest(output / "catalog.json"), "settings_schema_sha256": digest(output / "settings-schema.json")}
        (output / "cases").mkdir()
        for index, name in enumerate(sorted(runtime_machines, key=lambda value: (value.casefold(), value)), 1):
            case = {"index": index, "printer": name, "printer_model": runtime_machines[name]["printer_model"], "status": "failed"}
            case_start = time.monotonic()
            try:
                require(time.monotonic() - started < args.total_timeout, "Total qualification deadline exceeded before case")
                catalog = host.command({"command": "catalog", "printer": name})["catalog"]
                processes = sorted((row for row in catalog["processes"] if row.get("compatible") is True),
                                   key=lambda row: (not bool(re.search(r"\bStandard\b", row["name"], re.I)), row["name"].casefold(), row["name"]))
                case["compatible_process_names"] = [row["name"] for row in processes]
                require(processes, "No compatible process")
                candidates, attempts = [], []
                for process in processes:
                    require(time.monotonic() - started < args.total_timeout, "Total qualification deadline exceeded during process search")
                    catalog = host.command({"command": "catalog", "printer": name, "process": process["name"]})["catalog"]
                    candidates = sorted((row for row in catalog["filaments"] if row.get("compatible") is True and row["name"] in pla_names),
                                        key=lambda row: (not row["name"].startswith("Generic PLA"), row["name"].casefold(), row["name"]))
                    attempts.append({"process": process["name"], "compatible_PLA_names": [row["name"] for row in candidates]})
                    if candidates:
                        break
                case["process_search"] = attempts
                require(candidates, "No compatible source-resolved PLA filament for any compatible process")
                filament = candidates[0]
                selection = {"printer": name, "process": process["name"], "filaments": [filament["name"]], "filament_map": [1]}
                case["selection"] = selection
                case["compatibility_metadata"] = {"process": process, "filament": filament}
                profile = host.command({"command": "profiles", "selection": selection, "mesh": False})["profile"]
                config = host.command({"command": "config"})["config"]
                config_path = output / "cases" / ("%03d-config.json" % index)
                save(config_path, config)
                case["config_path"] = str(config_path.relative_to(output))
                case["config_sha256"] = digest(config_path)
                case["profile"] = profile
                case["inherited_source_geometry"] = machines[name]["expected_geometry"]
                case["checks"] = check_composition(runtime_machines[name], selection, profile, config, definitions, machines[name]["expected_geometry"])
                case["status"] = "passed"
            except Exception as error:
                case["error"] = str(error)
            case["elapsed_seconds"] = round(time.monotonic() - case_start, 6)
            report["cases"].append(case)
            save(output / "cases" / ("%03d-result.json" % index), case)
            if index % 8 == 0 or case["status"] != "passed":
                print(json.dumps({"progress": index, "total": len(machines), "passed": sum(row["status"] == "passed" for row in report["cases"]),
                                  "current": name, "status": case["status"], "error": case.get("error")}), flush=True)
        report["counts"] = dict(collections.Counter(row["status"] for row in report["cases"]))
        report["models"] = {model: dict(collections.Counter(row["status"] for row in report["cases"] if row["printer_model"] == model))
                            for model in sorted({row["printer_model"] for row in report["cases"]})}
        require(digest(binary) == binary_before and all(digest(ROOT / "native" / key) == value for key, value in core_hashes.items()),
                "Binary/core changed during qualification")
        require(tree_manifest(resources)["tree_sha256"] == manifest["tree_sha256"], "Resources changed during qualification")
        require(subprocess.check_output(["git", "-C", str(source), "rev-parse", "HEAD"], text=True, timeout=15).strip() == PIN and
                not subprocess.check_output(["git", "-C", str(source), "status", "--porcelain"], text=True, timeout=15),
                "Upstream source changed during qualification")
        report["provenance"]["binary_core_resources_unchanged_during_run"] = True
        report["provenance"]["upstream_pin_pristine_at_start_and_end"] = True
        report["success"] = len(report["cases"]) == len(machines) and report["counts"].get("passed", 0) == len(machines)
    except Exception as error:
        report["error"] = str(error)
    finally:
        if host:
            host.close()
        report["elapsed_seconds"] = round(time.monotonic() - started, 6)
        report["completed_utc"] = dt.datetime.now(dt.timezone.utc).isoformat()
        save(output / "printer-profile-qualification.json", report)
    print(json.dumps({"success": report["success"], "report": str(output / "printer-profile-qualification.json"),
                      "counts": report.get("counts", {}), "models": len(report.get("models", {})), "error": report.get("error")}), flush=True)
    return 0 if report["success"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
