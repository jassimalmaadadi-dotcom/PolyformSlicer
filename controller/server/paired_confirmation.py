"""One paired native Print tap, not hardware proof or permission for other jobs."""
import json
from . import print_review as review

SOURCE = "paired_native_print_confirmation"
DISPATCH_SOURCE = "paired_native_dispatch_authorization"
TTL = 30
KEYS = {"schema_version", "source", "readiness_id", "client_instance_id", "controller_id", "session_id",
        "printer_id", "stage_request_id", "print_review", "intended_request_id", "confirmed_at", "expires_at",
        "user_confirmed"}


def authorization(value):
    review.exact(value, KEYS)
    if (type(value["schema_version"]) is not int or value["schema_version"] != 2 or
            value["source"] != SOURCE or value["user_confirmed"] is not True):
        raise review.ReviewInvalid()
    for key in ("readiness_id", "client_instance_id", "controller_id", "session_id", "stage_request_id", "intended_request_id"):
        review.identifier(value[key])
    review.text(value["printer_id"])
    reference = value["print_review"]
    review.exact(reference, {"schema_version", "review_id", "review_sha256"})
    if type(reference["schema_version"]) is not int or reference["schema_version"] != 1:
        raise review.ReviewInvalid()
    review.identifier(reference["review_id"])
    digest = reference["review_sha256"]
    if not isinstance(digest, str) or len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
        raise review.ReviewInvalid()
    start, end = review.moment(value["confirmed_at"]), review.moment(value["expires_at"])
    if not start < end <= start + TTL:
        raise review.ReviewInvalid()
    return json.loads(review.canonical(value))
