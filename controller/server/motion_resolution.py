"""Bounded, internal-only no-actuator resolution of an audited legacy motion.

No report, filesystem absence or owner acknowledgement automatically resolves a
job. An offline operator must accept the sealed-code and runtime-continuity
proof, re-run the bound filesystem attestation, and import that exact package.
The original job and its admission binding never change; no execution authority
or retry is created here.
"""
import hashlib
import json
import math
import re
import uuid


class ResolutionInvalid(ValueError):
    pass


def require(value):
    if not value:
        raise ResolutionInvalid("invalid_motion_resolution")


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def digest(value):
    return hashlib.sha256(value).hexdigest()


def exact(value, keys):
    require(type(value) is dict and set(value) == set(keys.split()))


def number(value):
    require(type(value) in (int, float) and math.isfinite(value) and value > 0)
    return value


def identifier(value):
    require(type(value) is str and str(uuid.UUID(value)) == value)
    return value


def sha(value):
    require(type(value) is str and re.fullmatch(r"[a-f0-9]{64}", value) is not None)
    return value


def binding_copy(held):
    return {"binding": held["binding"], "parameters_hex": bytes(held["parameters"]).hex(),
            "context_hex": bytes(held["context"]).hex()}


def validate_attestation(value, row, held):
    from .service import parse_json, parameters
    from .motion_control import CONTEXT_KEYS, MotionQueuedBinding
    exact(value, "schema_version kind job_id historical_state historical_error job_sha256 binding_sha256 "
        "parameters_sha256 context_sha256 controller_session_id serial_sha256 qualification_id manifest_sha256 "
        "worker_sha256 qualification_sha256 database_device database_inode fresh_job_snapshot_rechecked admitted_at "
        "completed_at observed_at claim_absent ledger_empty lineage_predates_admission lineage claim_filename "
        "automatic_resolution replay_permitted physical_outcome_established limits")
    require(type(value["schema_version"]) is int and value["schema_version"] == 1 and
        value["kind"] == "motion_claim_absence_evidence" and row["kind"] in ("home", "jog") and
        row["state"] == value["historical_state"] == "uncertain" and
        row["error"] == value["historical_error"] == "motion_worker_result_invalid" and row["result"] is None and
        row["artifact"] is None and value["job_id"] == identifier(row["id"]) and held["job"] == row["id"] and
        value["claim_filename"] == row["id"] + ".json")
    for key in ("fresh_job_snapshot_rechecked", "claim_absent", "ledger_empty", "lineage_predates_admission"):
        require(value[key] is True)
    for key in ("automatic_resolution", "replay_permitted", "physical_outcome_established"):
        require(value[key] is False)
    for key in ("job_sha256", "binding_sha256", "parameters_sha256", "context_sha256", "serial_sha256",
                "manifest_sha256", "worker_sha256", "qualification_sha256"):
        sha(value[key])
    require(value["job_sha256"] == digest(canonical(dict(row))) and
        value["binding_sha256"] == digest(held["binding"].encode()) and
        value["parameters_sha256"] == digest(bytes(held["parameters"])) and
        value["context_sha256"] == digest(bytes(held["context"])))
    bound = MotionQueuedBinding(**parse_json(held["binding"].encode()),
        parameters_json=bytes(held["parameters"]), context_json=bytes(held["context"]))
    require((bound.job_id, bound.kind, bound.printer_id) == (row["id"], row["kind"], row["printer"]) and
        bound.controller_session_id == identifier(value["controller_session_id"]) and
        bound.qualification_id == identifier(value["qualification_id"]) and bound.serial_sha256 == value["serial_sha256"])
    identifier(bound.provider_id)
    values = parse_json(bound.parameters_json)
    parameters(row["kind"], values)
    require(values == json.loads(row["parameters"]) and canonical(values) == bound.parameters_json)
    context = parse_json(bound.context_json)
    require(set(context) == CONTEXT_KEYS and context["printerID"] == row["printer"] and
        context["idle"] is True and context["upgrading"] is False)
    identifier(context["sessionID"]); identifier(context["snapshotID"])
    for key in ("selectionGeneration", "hardwareGeneration"):
        require(type(context[key]) is int and 0 <= context[key] < 2**53)
    require(context["homeFlag"] is None or type(context["homeFlag"]) is int and 0 <= context["homeFlag"] <= 7)
    require(number(value["admitted_at"]) == min(number(row["created"]), number(bound.admitted_at)) and
        number(value["completed_at"]) == number(row["updated"]) and
        value["admitted_at"] <= row["created"] <= row["updated"] <= number(value["observed_at"]))
    require(type(bound.admitted_uptime) in (int, float) and math.isfinite(bound.admitted_uptime) and bound.admitted_uptime >= 0)
    for key in ("database_device", "database_inode"):
        require(type(value[key]) is int and value[key] > 0)
    require(type(value["limits"]) is list and 1 <= len(value["limits"]) <= 8 and
        all(type(x) is str and 0 < len(x) <= 512 for x in value["limits"]))
    lineage = value["lineage"]
    require(type(lineage) is list and len(lineage) == 3)
    for node, path in zip(lineage, (".", "private", "private/motion-state")):
        require(type(node) is dict and set(node) in (
            set("relative_to_host device inode uid mode links mtime_ns ctime_ns".split()),
            set("relative_to_host device inode uid mode links mtime_ns ctime_ns birthtime".split())))
        require(node["relative_to_host"] == path and type(node["mode"]) is int and node["mode"] == 0o700)
        for key in ("device", "inode", "links", "mtime_ns", "ctime_ns"):
            require(type(node[key]) is int and node[key] > 0)
        require(type(node["uid"]) is int and node["uid"] >= 0 and
            node["mtime_ns"] < value["admitted_at"] * 1e9 and node["ctime_ns"] < value["admitted_at"] * 1e9)
        if "birthtime" in node: require(number(node["birthtime"]) < value["admitted_at"])
    return bound


def validate_evidence(evidence, row, held, now):
    """Validate an explicit operator package, not a new source of evidence."""
    exact(evidence, "schema_version kind original_attestation revalidated_attestation sealed_files operator_acceptance")
    require(type(evidence["schema_version"]) is int and evidence["schema_version"] == 1 and
        evidence["kind"] == "operator_verified_motion_no_input" and len(canonical(evidence)) <= 49152)
    first, current, accepted = (evidence[k] for k in ("original_attestation", "revalidated_attestation", "operator_acceptance"))
    bound = validate_attestation(first, row, held)
    validate_attestation(current, row, held)
    require({k:v for k,v in first.items() if k != "observed_at"} ==
            {k:v for k,v in current.items() if k != "observed_at"} and
            first["observed_at"] <= current["observed_at"] <= number(now))
    # The operator rechecks every manifest-pinned file, including source files,
    # without accepting a recently replaced executable/configuration as history.
    files = evidence["sealed_files"]
    require(type(files) is list and 5 <= len(files) <= 128)
    roles = {}; paths = set()
    for item in files:
        exact(item, "path role sha256 ctime_ns mtime_ns")
        require(type(item["path"]) is str and item["path"].startswith("/") and len(item["path"]) <= 1024 and
            item["path"] not in paths and item["role"] in ("manifest", "config", "helper", "qualification", "source"))
        paths.add(item["path"]); sha(item["sha256"])
        for key in ("ctime_ns", "mtime_ns"):
            require(type(item[key]) is int and 0 < item[key] < first["admitted_at"] * 1e9)
        if item["role"] != "source":
            require(item["role"] not in roles); roles[item["role"]] = item
    require(set(roles) == {"manifest", "config", "helper", "qualification"} and
        roles["manifest"]["sha256"] == first["manifest_sha256"] and
        roles["helper"]["sha256"] == first["worker_sha256"] and
        roles["qualification"]["sha256"] == first["qualification_sha256"])
    exact(accepted, "schema_version kind job_id original_attestation_sha256 manifest_sha256 worker_sha256 "
        "qualification_sha256 controller_session_id continuity_receipt_sha256 code_ordering_receipt_sha256 "
        "accepted_at runtime_continuity_verified durable_claim_before_actuator_verified no_claim_deletion_verified "
        "ordinary_filesystem_and_clock_assumptions_accepted no_replay")
    require(type(accepted["schema_version"]) is int and accepted["schema_version"] == 1 and
        accepted["kind"] == "operator_accepted_motion_no_input_evidence" and accepted["job_id"] == row["id"] and
        accepted["original_attestation_sha256"] == digest(canonical(first)) and
        first["observed_at"] <= number(accepted["accepted_at"]) <= current["observed_at"])
    for key in ("manifest_sha256", "worker_sha256", "qualification_sha256", "controller_session_id"):
        require(accepted[key] == first[key])
    for key in ("continuity_receipt_sha256", "code_ordering_receipt_sha256"):
        sha(accepted[key])
    for key in ("runtime_continuity_verified", "durable_claim_before_actuator_verified", "no_claim_deletion_verified",
                "ordinary_filesystem_and_clock_assumptions_accepted", "no_replay"):
        require(accepted[key] is True)
    return bound


def make_audit(evidence, row, held, now):
    from .service import utc, timestamp
    # UTC milliseconds must not predate the supplied, higher precision evidence.
    resolved = utc(now)
    require(timestamp(resolved) >= evidence["revalidated_attestation"]["observed_at"])
    bound = validate_evidence(evidence, row, held, timestamp(resolved))
    receipt = {"schema_version": 1, "kind": "verified_no_input", "job_id": row["id"],
        "printer_id": row["printer"], "serial_sha256": bound.serial_sha256, "resolved_at": resolved,
        "original_error": "motion_worker_result_invalid", "evidence_sha256": digest(canonical(evidence))}
    return {"schema_version": 1, "receipt": receipt, "original_job": dict(row),
            "original_binding": binding_copy(held), "evidence": evidence}


def validated_receipt(audit, row, held, now):
    """Fail closed on a corrupt table or later alteration to historical data."""
    from .service import timestamp
    exact(audit, "schema_version receipt original_job original_binding evidence")
    require(type(audit["schema_version"]) is int and audit["schema_version"] == 1 and
        audit["original_job"] == dict(row) and audit["original_binding"] == binding_copy(held))
    receipt = audit["receipt"]
    exact(receipt, "schema_version kind job_id printer_id serial_sha256 resolved_at original_error evidence_sha256")
    resolved = timestamp(receipt["resolved_at"])
    require(resolved <= number(now))
    expected = make_audit(audit["evidence"], row, held, resolved)
    require(canonical(audit) == canonical(expected))
    return dict(receipt)


def review_candidate(row, held):
    """Exact unknown-input history; this does not establish physical outcome."""
    from .service import parse_json, parameters, utc, timestamp
    from .motion_control import MotionQueuedBinding, CONTEXT_KEYS, validate_service_result
    require(row is not None and held is not None and row["kind"] in ("home", "jog") and
        row["state"] == "uncertain" and row["error"] == "motion_outcome_unknown" and
        row["artifact"] is None and held["job"] == identifier(row["id"]))
    bound = MotionQueuedBinding(**parse_json(held["binding"].encode()),
        parameters_json=bytes(held["parameters"]), context_json=bytes(held["context"]))
    require((bound.job_id, bound.kind, bound.printer_id) == (row["id"], row["kind"], row["printer"]))
    sha(row["body_sha"])
    require(number(row["expires"]) > number(row["created"]))
    for key in ("controller_session_id", "provider_id", "qualification_id"):
        identifier(getattr(bound, key))
    sha(bound.serial_sha256)
    values = parse_json(row["parameters"].encode())
    parameters(row["kind"], values)
    require(canonical(values) == bound.parameters_json)
    context = parse_json(bound.context_json)
    require(set(context) == CONTEXT_KEYS and canonical(context) == bound.context_json)
    require(number(bound.admitted_at) <= number(row["created"]) <= number(row["updated"]) and
        type(bound.admitted_uptime) in (int, float) and math.isfinite(bound.admitted_uptime) and bound.admitted_uptime >= 0 and
        timestamp(context["observedAt"]) <= row["created"])
    result = parse_json(row["result"].encode())
    validate_service_result(result, {"id": row["id"], "kind": row["kind"], "printer_id": row["printer"],
        "parameters": values}, "uncertain", expected_serial=bound.serial_sha256)
    details = result["details"]
    require(details["outcome"] == "unknown" and details["qualificationID"] == bound.qualification_id and
        canonical({"homeFlag": None, **details["context"]}) == bound.context_json)
    return {"job_id": row["id"], "kind": row["kind"], "created_at": utc(row["created"]),
        "printer_serial_sha256": bound.serial_sha256, "record_sha256": digest(canonical(dict(row))),
        "binding_sha256": digest(canonical(binding_copy(held)))}


ACK_KEYS = "schema_version acknowledgment_id controller_id session_id client_instance_id printer_serial_sha256 record_sha256 binding_sha256 previous_motion_finished no_motion_pending no_retry_confirmed"
RECEIPT_KEYS = "schema_version acknowledgment_id job_id kind printer_serial_sha256 record_sha256 binding_sha256 resolved_at"


def acknowledgment_request(value):
    exact(value, ACK_KEYS)
    require(type(value["schema_version"]) is int and value["schema_version"] == 1)
    for key in ("acknowledgment_id", "controller_id", "session_id", "client_instance_id"):
        identifier(value[key])
    for key in ("printer_serial_sha256", "record_sha256", "binding_sha256"):
        sha(value[key])
    for key in ("previous_motion_finished", "no_motion_pending", "no_retry_confirmed"):
        require(value[key] is True)
    return value


def acknowledgment_observation(value, row, candidate, now):
    """Accept only the authenticated runtime DTO, never the legacy UI card."""
    from .service import timestamp
    from .motion_runtime import _STATUS_KEYS, ACTION_PARAMETERS
    exact(value, " ".join(_STATUS_KEYS | {"actions"}))
    require(type(value["schema_version"]) is int and value["schema_version"] == 1 and
        value["printer_id"] == row["printer"] and value["serial_sha256"] == candidate["printer_serial_sha256"] and
        value["idle"] is True and value["upgrading"] is False)
    for key in ("adapter_session_id", "provider_id", "snapshot_id"):
        identifier(value[key])
    for key in ("selection_generation", "hardware_generation", "revision"):
        require(type(value[key]) is int and 0 <= value[key] < 2**53)
    require(value["home_flags"] is None or type(value["home_flags"]) is int and 0 <= value["home_flags"] <= 7)
    require(type(value["actions"]) is dict and set(value["actions"]) == set(ACTION_PARAMETERS) and
        all(type(v) is bool for v in value["actions"].values()))
    require(type(value["observed_at"]) is str and
        re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z", value["observed_at"]) is not None)
    observed = timestamp(value["observed_at"])
    require(number(row["updated"]) < observed <= number(now) and 0 <= now - observed <= 15)


def acknowledgment_audit(request, observation, row, held, now):
    from .service import utc, timestamp
    acknowledgment_request(request)
    candidate = review_candidate(row, held)
    require(all(request[key] == candidate[key] for key in ("printer_serial_sha256", "record_sha256", "binding_sha256")))
    resolved_at = utc(now)
    # The server's millisecond serialization must not predate the evidence.
    require(timestamp(resolved_at) >= timestamp(observation["observed_at"]))
    acknowledgment_observation(observation, row, candidate, timestamp(resolved_at))
    receipt = {"schema_version": 1, "acknowledgment_id": request["acknowledgment_id"],
        **{key: candidate[key] for key in ("job_id", "kind", "printer_serial_sha256", "record_sha256", "binding_sha256")},
        "resolved_at": resolved_at}
    return {"schema_version": 1, "receipt": receipt, "request": request, "observation": observation,
        "original_job": dict(row), "original_binding": binding_copy(held)}


def validated_acknowledgment(audit, row, held, now):
    from .service import timestamp
    exact(audit, "schema_version receipt request observation original_job original_binding")
    require(type(audit["schema_version"]) is int and audit["schema_version"] == 1 and
        audit["original_job"] == dict(row) and audit["original_binding"] == binding_copy(held))
    exact(audit["receipt"], RECEIPT_KEYS)
    resolved = timestamp(audit["receipt"]["resolved_at"])
    require(resolved <= number(now))
    expected = acknowledgment_audit(audit["request"], audit["observation"], row, held, resolved)
    require(canonical(audit) == canonical(expected))
    return dict(audit["receipt"])
