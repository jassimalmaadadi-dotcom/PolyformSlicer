# Immutable print-review extension v1

This is non-actuating review safety plumbing. The launcher and supervisor do not
qualify Print. `print_acceptance_unqualified` still rejects every print success;
neither review creation nor a digest proves vendor acceptance. Existing preparation,
status, storage and uncertainty-fence semantics remain in force. No physical-job
resolution API is added.

## HTTP contract

Authenticated `GET /v1/contracts/print-review` returns `schema_version: 1`,
`review_supported: true`, `dispatch_qualified: false`, and
`acceptance_qualified: false`. Clients must negotiate this extension explicitly.
API v1 preparation requests keep their existing exact parameter set.

`POST /v1/print-reviews` takes exactly:

```json
{
  "schema_version": 1,
  "controller_id": "UUID",
  "session_id": "UUID",
  "printer_id": "controller-local target ID",
  "artifact_id": "UUID",
  "parameters": {
    "plate_index": 1,
    "artifact_sha256": "lowercase SHA-256",
    "artifact_byte_count": 1,
    "project_revision": 0
  }
}
```

It returns `201 {"review": PrintReviewV1}`. Creation validates the uploaded
artifact's immutable UUID/hash/count/plate and freezes the client revision. It
also compares the complete intent against the trusted adapter's currently loaded
prepared artifact; known mismatches are rejected with `print_review_binding_mismatch`.
An unknown loaded artifact adds `prepared_artifact_unqualified`, so uploaded bytes
alone cannot be represented as a qualified review. The
client cannot submit hardware observations, options, qualification, or blockers.
An unavailable or unqualified trusted observation produces a readable blocked
review with explicit null/empty/unknown fields. It never enables a capability.

`GET /v1/print-reviews/{review_id}` returns the same `{"review": ...}`. Reads remain
available after restart and expiry; they do not renew or qualify the record.
There is no review update, delete, consumption-reset or uncertainty-resolution
route. A new review is required after an invalidating change.

## PrintReviewV1 fields

- `schema_version`, server-issued `review_id`, `review_sha256`, `controller_id`,
  boot `session_id`, trusted `paired_client_id` (UUID or null), `created_at`,
  `expires_at`, and sorted unique `blockers`.
- `adapter`: exact `id`, `version`, `session_generation` (UUID). Unknown values
  are null. The generation represents the genuine adapter's qualified session
  lease; this server does not manufacture or qualify a live lease.
- `target`: exact `printer_id`, `serial`, `model`, `firmware`,
  `selection_generation`, `hardware_generation`. Critical unknown identities
  block dispatch; a display name cannot replace a verified serial.
- `artifact`: exact `artifact_id`, `sha256`, `byte_count`, `plate_index`,
  `project_revision`. Revision is a JSON integer in `0..<2^63`; booleans are invalid.
- `mapping`: sorted by `filament_index` (0 through 63), with exact fields
  `project_filament_group` (index + 1), `ams_id`, `slot_id`, `material_type`,
  `slot_generation`, `nozzle_side`, `hotend_identifier`, `rack_id`,
  `nozzle_diameter_um`, `nozzle_type`, `nozzle_generation`.
  Side/identifier pairs are right/R or left/L. Rack ID is independently observed
  and may be null for a main hotend; it is not a filament index. Integer micrometres
  avoid floating-point diameter canonicalization. AMS slot identities/generation
  are required when `use_ams` is true; absent required facts block dispatch.
- `options`: exact `plate_surface`; `bed_leveling`, `flow_calibration`, and
  `nozzle_offset_calibration` in auto/on/off/unknown; `timelapse` and `use_ams`
  as bool or null. No unobserved vibration option is fabricated.
- `observation`: exact `id`, `observed_at`, `source_reported_at`, `source`,
  `qualified`, `freshness_method`, `receipt_id`. Freshness method is unqualified,
  vendor_report, or qualified_live_ui. A trusted qualified UI observation may
  omit vendor report time; it requires a receipt and bounded observation age.
  Vendor-report freshness requires a separate non-stale report time. Missing
  trusted qualification is blocked. These flags are not accepted from HTTP.

UUID generations and observation/receipt IDs are canonical lowercase UUIDs or
explicit null. The trusted paired-client identity is an optional constructor
input, not an arbitrary client assertion or credential. Existing launchers do
not configure it; the resulting review is blocked until pairing is qualified.
The trusted internal `publish_print_review_context(worker_id, context)` validates
an exact typed shape and copies it. Its exact top-level fields are `schema_version`,
`adapter`, `target`, `artifact`, `mapping`, `options`, `observation`, and `blockers`.
The trusted `artifact` is the loaded/prepared observation with exact
`artifact_id`, `sha256`, `byte_count`, `plate_index`, `project_revision`, or null
when it is unqualified. UUID/hash/count/plate/revision are all compared to the
creation request. This observation cannot come from HTTP client fields. It never
changes worker capabilities.

## Digest and lifecycle

SHA-256 covers the UTF-8 canonical immutable review body **excluding**
`review_sha256`: recursively sorted object keys, compact comma/colon separators,
unescaped Unicode, no NaN/Infinity, mapping sorted by filament index, blockers
sorted and unique, and generated timestamps `YYYY-MM-DDTHH:mm:ss.SSSZ`. The stored
canonical bytes are the authority; clients may preserve the digest as an opaque
integrity binding. This is not a cryptographic signature.

Review lifetime is at most 60 seconds and also ends at the relevant observation
freshness bound (15 seconds). Wall and monotonic expiry checks both apply. A boot
session change always invalidates dispatch eligibility; historical reads remain
unchanged. Renewed observations cannot extend an existing review's lifetime or
remove its blockers. Fresh observations with unchanged adapter/target/mapping/
options may support the existing review until its original expiry.

Future `print` POSTs use the existing job fields with `project_revision` added to
the three artifact parameters and one top-level reference:

```json
{"print_review": {"schema_version": 1, "review_id": "UUID", "review_sha256": "SHA-256"}}
```

The server reserves a review for exactly one new attempt UUID in the same SQLite
transaction as accepting the job. Same UUID/same exact request returns the
existing job. A different UUID cannot reuse the review, including after a known
preaction failure; a fresh review is needed. Consumption is durable and separate
from the immutable review body. No retry or clearing occurs at restart.

Admission, claim, transition to running, and `authorize_print_dispatch` recheck
the digest, boot/pairing, immutable artifact/revision and the current trusted
prepared artifact, exact target and adapter
generations, typed mapping/options, blockers, freshness and consumption. The
existing persisted uncertain-start fence has precedence. Before any future
qualified dispatch, the supervisor calls the last ledger check after durable
running and passes its full `printReview` to the worker; the worker must separately
revalidate the live lease/scene immediately before a semantic Send. This server
check cannot establish hardware truth or prevent an external GUI change after
the check. The live adapter remains unqualified and Print disabled.
