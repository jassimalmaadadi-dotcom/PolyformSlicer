"""Conditional owner authorization; this module never observes or sends to a printer."""
import hashlib
from . import print_review as review, print_dispatch, paired_confirmation

MODE = "guarded_dispatch"
SOURCE = "owner_supervised_dispatch_authorization"
ADMISSION_TTL = 15
EXECUTION_TTL = 25
AUTH_KEYS = {"schema_version", "source", "authorization_id", "readiness_id", "client_instance_id",
             "controller_id", "session_id", "printer_id", "stage_request_id", "print_review", "artifact",
             "issued_at", "admission_expires_at", "owner_expires_at", "review_expires_at"}
PAIRED_AUTH_KEYS = AUTH_KEYS | {"intended_request_id"}
EXECUTION_KEYS = {"schema_version", "readiness_id", "original_owner_expires_at", "original_review_expires_at",
                  "issued_at", "execution_expires_at"}
DETAIL_KEYS = print_dispatch.DETAIL_KEYS | {"mode", "dispatch_authorization", "execution_authorization", "dispatch_observed_at"}


def owner_authorization(value):
    return (paired_confirmation.authorization(value) if isinstance(value, dict) and value.get("schema_version") == 2
            else print_dispatch.authorization(value))


def validate_authorization(value):
    """Separate versions cannot borrow each other's authorization source or fields."""
    if not isinstance(value, dict): raise review.ReviewInvalid()
    version = value.get("schema_version")
    if type(version) is not int: raise review.ReviewInvalid()
    if version == 1:
        review.exact(value, AUTH_KEYS)
        if value["source"] != SOURCE: raise review.ReviewInvalid()
    elif version == 2:
        review.exact(value, PAIRED_AUTH_KEYS)
        if value["source"] != paired_confirmation.DISPATCH_SOURCE: raise review.ReviewInvalid()
        review.identifier(value["intended_request_id"])
    else: raise review.ReviewInvalid()


def reference(value):
    review.exact(value, {"schema_version", "authorization_id"})
    if type(value["schema_version"]) is not int or value["schema_version"] != 1:
        raise review.ReviewInvalid()
    review.identifier(value["authorization_id"])


def validate_outcome(result, binding, job_id, dispatch_at, now):
    """Version two cannot inherit a legacy result or self-assert execution permission."""
    review.exact(result, {"evidence", "details"})
    d = result["details"]
    review.exact(d, DETAIL_KEYS | ({'task_baseline'} if 'task_baseline' in d else set()))
    auth = binding["dispatch_authorization"]
    expected_ref = {"schema_version": 1, "authorization_id": auth["authorization_id"]}
    if (type(d["schema_version"]) is not int or d["schema_version"] != 2 or d["mode"] != MODE or
            review.canonical(d["dispatch_authorization"]) != review.canonical(expected_ref) or
            review.canonical(d["execution_authorization"]) != review.canonical(binding["execution_authorization"])):
        raise review.ReviewInvalid()
    normalized = {k: d[k] for k in print_dispatch.DETAIL_KEYS}
    normalized["schema_version"] = 1
    if "task_baseline" in d: normalized["task_baseline"] = d["task_baseline"]
    # The old validator checks all frozen identity/artifact and task correlation
    # fields. Its gate is an identity container here, never a hardware claim.
    legacy = {"gate": auth, "review": binding["review"], "process": binding["process"]}
    earliest = dispatch_at if dispatch_at is not None else review.moment(auth["issued_at"])
    state = print_dispatch.validate_outcome({"evidence": result["evidence"], "details": normalized}, legacy, job_id, earliest, now)
    source = d["dispatch_observed_at"]
    execution = binding["execution_authorization"]
    if d["send_attempted"]:
        if execution is None or dispatch_at is None or source is None: raise review.ReviewInvalid()
        sent, observed = review.moment(d["send_attempted_at"]), review.moment(source)
        if not dispatch_at <= observed <= sent or not 0 <= sent - observed < review.OBSERVATION_TTL:
            raise review.ReviewInvalid()
        if not dispatch_at <= sent < min(review.moment(execution["execution_expires_at"]),
                                        review.moment(auth["owner_expires_at"]), review.moment(auth["review_expires_at"])):
            raise review.ReviewInvalid()
    elif source is not None:
        # Preserve an actual completed observation even when the final input
        # was denied; do not fabricate a source timestamp for an unsupported path.
        if review.moment(source) > review.moment(d["observed_at"]): raise review.ReviewInvalid()
    return state


def not_sent(binding, job_id, observed_at):
    """Definitive before-helper refusal. No observation or Send time is invented."""
    auth, snapshot = binding["dispatch_authorization"], binding["review"]
    return {"evidence": "print_dispatch_observed", "details": {
        "schema_version": 2, "mode": MODE, "job_id": job_id, "readiness_id": auth["readiness_id"],
        "client_instance_id": auth["client_instance_id"], "controller_id": auth["controller_id"], "session_id": auth["session_id"],
        "stage_request_id": auth["stage_request_id"], "print_review": auth["print_review"], "artifact": auth["artifact"],
        "printer_id": auth["printer_id"], "serial_sha256": hashlib.sha256(snapshot["target"]["serial"].encode()).hexdigest(),
        "adapter": {k: snapshot["adapter"][k] for k in ("id", "version")},
        "process_id": binding["process"][0], "process_started_at": binding["process"][1],
        "dispatch_authorization": {"schema_version": 1, "authorization_id": auth["authorization_id"]},
        "execution_authorization": binding["execution_authorization"], "dispatch_observed_at": None,
        "send_attempted": False, "send_attempted_at": None, "observed_at": observed_at,
        "outcome": {"kind": "not_sent", "staged_filename": "stage-" + auth["stage_request_id"] + ".gcode.3mf",
                    "task_state": None, "correlation_id": None}}}
