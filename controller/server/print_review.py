"""Versioned review data only. No capability publication or physical commands."""
from datetime import datetime
import json
import re
import uuid

SCHEMA_VERSION = 1
REVIEW_TTL = 120
OBSERVATION_TTL = 15
CONTEXT_KEYS = {"schema_version", "adapter", "target", "artifact", "mapping", "options", "observation", "blockers"}
ARTIFACT_KEYS = {"artifact_id", "sha256", "byte_count", "plate_index", "project_revision"}
ADAPTER_KEYS = {"id", "version", "session_generation"}
TARGET_KEYS = {"printer_id", "serial", "model", "firmware", "selection_generation", "hardware_generation"}
MAPPING_KEYS = {"filament_index", "project_filament_group", "ams_id", "slot_id", "material_type",
                "slot_generation", "nozzle_side", "hotend_identifier", "rack_id", "nozzle_diameter_um",
                "nozzle_type", "nozzle_generation"}
OPTION_KEYS = {"plate_surface", "bed_leveling", "flow_calibration", "nozzle_offset_calibration", "timelapse", "use_ams"}
OBSERVATION_KEYS = {"id", "observed_at", "source_reported_at", "source", "qualified", "freshness_method", "receipt_id"}


class ReviewInvalid(ValueError):
    pass


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode("utf-8")


def exact(value, keys):
    if not isinstance(value, dict) or set(value) != keys:
        raise ReviewInvalid()


def text(value, nullable=False):
    if value is None and nullable:
        return
    if not isinstance(value, str) or not 1 <= len(value.encode("utf-8")) <= 256 or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise ReviewInvalid()


def identifier(value, nullable=False):
    if value is None and nullable:
        return
    if not isinstance(value, str):
        raise ReviewInvalid()
    try:
        if str(uuid.UUID(value)) != value:
            raise ReviewInvalid()
    except (ValueError, AttributeError):
        raise ReviewInvalid() from None


def moment(value):
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            raise ValueError()
        return parsed.timestamp()
    except (ValueError, TypeError, AttributeError, OverflowError):
        raise ReviewInvalid() from None


def validate_context(value):
    exact(value, CONTEXT_KEYS)
    if type(value["schema_version"]) is not int or value["schema_version"] != SCHEMA_VERSION:
        raise ReviewInvalid()
    exact(value["adapter"], ADAPTER_KEYS)
    exact(value["target"], TARGET_KEYS)
    exact(value["options"], OPTION_KEYS)
    exact(value["observation"], OBSERVATION_KEYS)
    artifact = value["artifact"]
    if artifact is not None:
        exact(artifact, ARTIFACT_KEYS)
        identifier(artifact["artifact_id"])
        if not isinstance(artifact["sha256"], str) or re.fullmatch(r"[0-9a-f]{64}", artifact["sha256"]) is None:
            raise ReviewInvalid()
        for key, lower, upper in (("byte_count", 1, 1 << 30), ("plate_index", 1, 64), ("project_revision", 0, 2**63 - 1)):
            if type(artifact[key]) is not int or not lower <= artifact[key] <= upper:
                raise ReviewInvalid()
    for key in ("id", "version"):
        text(value["adapter"][key], nullable=True)
    identifier(value["adapter"]["session_generation"], nullable=True)
    for key in ("printer_id", "serial", "model", "firmware"):
        text(value["target"][key], nullable=key != "printer_id")
    for key in ("selection_generation", "hardware_generation"):
        identifier(value["target"][key], nullable=True)
    options = value["options"]
    text(options["plate_surface"], nullable=True)
    for key in ("bed_leveling", "flow_calibration", "nozzle_offset_calibration"):
        if options[key] not in ("auto", "on", "off", "unknown"):
            raise ReviewInvalid()
    for key in ("timelapse", "use_ams"):
        if options[key] is not None and type(options[key]) is not bool:
            raise ReviewInvalid()
    mappings = value["mapping"]
    if not isinstance(mappings, list) or len(mappings) > 64:
        raise ReviewInvalid()
    seen = set()
    for item in mappings:
        exact(item, MAPPING_KEYS)
        index = item["filament_index"]
        if type(index) is not int or not 0 <= index < 64 or index in seen or type(item["project_filament_group"]) is not int or item["project_filament_group"] != index + 1:
            raise ReviewInvalid()
        seen.add(index)
        for key in ("ams_id", "slot_id", "material_type", "rack_id", "nozzle_type"):
            text(item[key], nullable=True)
        for key in ("slot_generation", "nozzle_generation"):
            identifier(item[key], nullable=True)
        if (item["nozzle_side"], item["hotend_identifier"]) not in (("right", "R"), ("left", "L"), (None, None)):
            raise ReviewInvalid()
        diameter = item["nozzle_diameter_um"]
        if diameter is not None and (type(diameter) is not int or not 100 <= diameter <= 2000):
            raise ReviewInvalid()
    obs = value["observation"]
    for key in ("id", "receipt_id"):
        identifier(obs[key], nullable=True)
    for key in ("observed_at", "source_reported_at"):
        if obs[key] is not None:
            moment(obs[key])
    text(obs["source"], nullable=True)
    if type(obs["qualified"]) is not bool or obs["freshness_method"] not in ("unqualified", "vendor_report", "qualified_live_ui"):
        raise ReviewInvalid()
    if not isinstance(value["blockers"], list) or len(value["blockers"]) > 32 or any(not isinstance(v, str) or re.fullmatch(r"[a-z][a-z0-9_]{0,63}", v) is None for v in value["blockers"]):
        raise ReviewInvalid()
    if len(canonical(value)) > 16_384:
        raise ReviewInvalid()
    # Canonical array order is part of the contract; caller data is not mutated.
    result = json.loads(canonical(value))
    result["mapping"].sort(key=lambda v: v["filament_index"])
    result["blockers"] = sorted(set(result["blockers"]))
    return result


def empty_context(printer_id):
    return {"schema_version": 1, "adapter": dict.fromkeys(ADAPTER_KEYS), "artifact": None,
            "target": {**dict.fromkeys(TARGET_KEYS), "printer_id": printer_id}, "mapping": [],
            "options": {"plate_surface": None, "bed_leveling": "unknown", "flow_calibration": "unknown",
                        "nozzle_offset_calibration": "unknown", "timelapse": None, "use_ams": None},
            "observation": {"id": None, "observed_at": None, "source_reported_at": None, "source": None,
                            "qualified": False, "freshness_method": "unqualified", "receipt_id": None},
            "blockers": ["print_review_context_unavailable"]}


def blockers(context, now):
    result = set(context["blockers"])
    if context["artifact"] is None:
        result.add("prepared_artifact_unqualified")
    if any(v is None for v in context["adapter"].values()):
        result.add("adapter_identity_unqualified")
    if any(v is None for v in context["target"].values()):
        result.add("hardware_identity_unqualified")
    if not context["mapping"]:
        result.add("material_mapping_unqualified")
    for item in context["mapping"]:
        required = ("material_type", "nozzle_side", "hotend_identifier", "nozzle_diameter_um", "nozzle_type", "nozzle_generation")
        if context["options"]["use_ams"] is True:
            required += ("ams_id", "slot_id", "slot_generation")
        if any(item[k] is None for k in required):
            result.add("material_mapping_unqualified")
    if any(v is None or v == "unknown" for v in context["options"].values()):
        result.add("print_options_unqualified")
    obs = context["observation"]
    if not obs["qualified"] or not obs["id"] or not obs["source"] or not obs["receipt_id"] or obs["freshness_method"] == "unqualified":
        result.add("review_observation_unqualified")
    if obs["observed_at"] is None or not -5 <= now - moment(obs["observed_at"]) < OBSERVATION_TTL:
        result.add("review_observation_stale")
    if obs["freshness_method"] == "vendor_report" and (obs["source_reported_at"] is None or not -5 <= now - moment(obs["source_reported_at"]) < OBSERVATION_TTL):
        result.add("vendor_report_stale")
    return sorted(result)
