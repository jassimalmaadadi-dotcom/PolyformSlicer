# Private Mac controller backend

Python standard library HTTPS server and durable job ledger. It has **no printer connection, account integration, subprocess launcher, or UI automation**. Every operation is unavailable until a trusted in-process worker adapter advertises qualified capability and a fresh selected-printer observation. The executable CLI deliberately starts with no such adapter. Synthetic tests use local fixtures only.

## Run

From the repository root, initialize a new private directory/configuration once:

```sh
python3 -B -m controller.server \
  --config /ABS/PRIVATE/controller/config.json --init-config
```

The containing directory must be owned by the current user and mode0700; it is created if absent. Config is exclusive0600, contains a persistent random controller UUID and256-bit random bearer token, and is never printed. An existing config is not replaced. Keep config/state outside version control. Pair the native app through the separate private configuration flow; never place the token in URLs or logs.

Supply a TLS certificate/key whose SAN matches the hostname/IP used by the native client. Use an explicitly trusted/pinned certificate in that client; do not disable certificate or hostname verification. The server requires TLS1.2+ and does not generate or weaken a certificate.

```sh
python3 -B -m controller.server \
  --config /ABS/PRIVATE/controller/config.json \
  --state /ABS/PRIVATE/controller/state \
  --cert /ABS/PRIVATE/controller/server-cert.pem \
  --key /ABS/PRIVATE/controller/server-key.pem \
  --bind 127.0.0.1 --port 9443
```

Loopback is the default. For an explicitly authorized LAN prototype, set `--bind` to the intended local interface address and pair that exact TLS identity. The API is private bearer-authenticated, not a public Internet service. Only one process can own a state directory. The client should reject redirects and must not automatically retry mutations.

## Exact API v1

All routes require `Authorization: Bearer <token>`. JSON responses use UTF-8, `Cache-Control: no-store`, explicit Content-Length and connection close. Errors are `{ "error": { "code": "fixed_category", "message": "Request rejected." } }` (timeout/internal messages are also fixed). No payload, request, token or raw exception logging. Chunked request bodies are rejected. Mutation Content-Length is required; duplicate/invalid lengths are rejected.

| Method/path | Request | Response |
|---|---|---|
| `GET /v1/health` | No body |200 `{api_version:1,controller_id,session_id,ok:true}` |
| `GET /v1/status` | No body |200 health fields plus `worker:{connected,heartbeat_age_seconds}`, `capabilities:{refresh_status,jog,home,ams_dry_start,ams_dry_stop,prepare_print,print}`, `printer` below |
| `PUT /v1/artifacts/{uuid}` | Raw bytes, `Content-Type: application/octet-stream`, `Content-Length:1..1073741824`, `X-Artifact-SHA256:lowercase64hex` |201 `{artifact_id,sha256,byte_count}`;200 identical duplicate;409 conflicting UUID, active upload or storage conflict;422 digest/archive failure |
| `POST /v1/jobs` | JSON <=65536 bytes with body below |201 `{job:...}`;200 exact duplicate;409 unavailable capability/stale selection/session/idempotency conflict |
| `GET /v1/jobs/{uuid}` | No body |200 `{job:...}` or404 `job_not_found` |
| `POST /v1/jobs/{uuid}/reconcile` | Exact controller/session/printer binding; see `PREPARATION.md` |202 `{job}` for explicit read-only inspection of uncertain preparation;200 already succeeded;409 unsupported/unavailable/context mismatch |

UUID strings may contain upper/lowercase hex and are returned in canonical lowercase. `controller_id` persists with config; `session_id` changes on every server boot. All dates are RFC3339 UTC. Printer schema is null or exactly:

```json
{"id":"worker-selected-opaque-id","name":"display-name","state":"idle","observed_at":"2026-10-13T00:00:00.000Z","cloud_connected":true}
```

States are `idle|preparing|printing|paused|finished|failed|unknown`. A worker heartbeat older than15seconds or printer observation older than30seconds disables advertised capabilities. Future observations beyond5seconds are rejected for actuation. Actuation requires exact printer identity, `idle`, and `cloud_connected:true`; status refresh and non-actuating preparation do not require idle/cloud. No worker or unbound accessibility inventory means all capabilities remainfalse.

POST body (the following is structural, not a ready-to-send operation):

```text
{id:UUID, controller_id:UUID, session_id:UUID,
 kind:one_of_seven_kinds, printer_id:string,
 parameters:object, artifact_id?:UUID}
```

Reserved parameter schemas are strict. They do **not** assert that any genuine Studio UI supports these operations yet:

| Kind | Parameters |
|---|---|
| `refresh_status` | `{}` |
| `jog` | `{axis:"x"|"y"|"z",distance_mm:-10|-1|1|10}`; no arbitrary feed rate |
| `home` | `{axes:["x","y","z"]}` only |
| `ams_dry_start` | `{ams_id:string,temperature_c:integer40..70,duration_minutes:integer30..1440}` |
| `ams_dry_stop` | `{ams_id:string}` |
| `prepare_print` | Same artifact/plate/hash/count fields as print; opens/inspects package only, never Send; see `PREPARATION.md` |
| `print` | `{plate_index:integer1..64,artifact_sha256:lowercase64hex,artifact_byte_count:integer1..1073741824}` plus required `artifact_id` |

All other parameter keys are rejected. AMS IDs are bounded ASCII alphanumeric/underscore/hyphen. Artifact ID, SHA256, count and contained plate must match. No print options, nozzle mapping, or AMS defaults are inferred. **Print must remain unavailable** until the real worker can preserve the approved exact plate/options/material mapping via genuine Studio UI; changing that schema requires coordination with the native client.

A job contains `id,kind,printer_id,parameters,artifact_id,state,created_at,expires_at,updated_at,result,error`. Artifact/result/error may be null; errors otherwise contain `code`. Idempotency is exact raw JSON-body SHA256 plus UUID, including whitespace/key order. A duplicate returns the original durable state even after restart and never creates a new execution. Clients retain the original UUID/body and reconcile unknown outcomes with GET; a new UUID is a new user-authorized operation.

## Worker boundary and state semantics

`ControllerService` provides internal Python methods. None is exposed over HTTP:

1. `worker_update(worker_id, capabilities, printer)` supplies genuine qualified observation/capabilities. Accessibility inventory alone is insufficient; the current Swift worker's diagnostic commands are not bound printer observations.
2. `claim_next(worker_id)` returns at most one `{job,claim_token,artifact}`. Claim tokens never appear in client API responses. `artifact` is null or private `{path,sha,bytes}` for the immutable local package. This transitions `accepted → awaiting_execution` and prevents a second concurrent claimed job.
3. `mark_running(job_id,claim_token)` must happen **before** a possible UI actuation. It rechecks current worker freshness and target, plus idle/Cloud for physical actions; preparation and refresh are exempt from idle/Cloud. The worker must independently recheck actual foreground/app/printer context at the UI boundary.
4. `renew_claim(job_id,claim_token)` renews a120second monotonic lease while the same worker is demonstrably alive. Do not keep a dead subprocess alive by renewing on its behalf.
5. `complete(job_id,claim_token,state,result=None,error=None)` accepts `succeeded|failed|uncertain`. Success requires prior running state and evidence allowed for that exact kind; preparation additionally requires exact persisted artifact/request/target details. See `PREPARATION.md` for the allowlists. The whole result stays below16KiB. Errors are bounded lowercase category codes, not raw AX/exception text. Worker diagnostic `accessibility_inventory` is not success evidence.

The result evidence is mandatory to distinguish a confirmed UI operation, printer acceptance, and observed execution. **`succeeded` never means “the object finished printing.”** Rejected/unavailable API calls do not enqueue anything. Accepted work expires after300seconds measured monotonically. A claimed job whose lease expires becomes uncertain; late completion is refused. Replacing a worker or changing selected-printer identity makes claimed/running jobs uncertain and accepted jobs failed. Server restart applies the same rule. There is no automatic replay, retry, cancellation control, or deletion endpoint.

The optional separate CLI adapter sends bound worker JSON `{requestId:job.id,command:job.kind,printerId:job.printer_id,parameters,artifactPath?}` after claim/mark-running, then correlate its response to the same UUID/claim. See `SUPERVISOR.md` and `PREPARATION.md`; the root operator owns live permission, UI and printer actions. Preparation remains disabled pending live qualification, and transport/ledger code is independent of the chosen execution adapter. A worker crash, lost reply, or ambiguous UI action must complete uncertain, never infer failure-and-resubmit.

## Storage/transport bounds

SQLite WAL with FULL synchronization stores the ledger; state/database/config are private. One upload at a time; four HTTPS connections maximum. Socket/TLS timeout10seconds; JSON read deadline30seconds; upload deadline300seconds; ZIP validation deadline60seconds. Upload and decompression use64KiB chunks. The default disk budget4GiB counts actual artifact-file bytes including orphan/incoming files; configured preparation includes the retained stage root and diagnostic captures in the same total. Startup and each allocation rescan under an exclusive no-follow private POSIX storage lock. New writes must also leave512MiB available space. Duplicate uploads need temporary space even when their immutable artifact already exists. The trusted optional policy fields and common server/worker lock protocol are documented in `PREPARATION.md`. Incoming owned temporary files are cleaned after request failure; durable history/objects and unresolved retained stages are not deleted automatically.

Validated archives are linked exclusively to `SHA256-UUID.3mf`, mode0400, in a0700 directory, then recorded durably. Existing objects are never overwritten. In the standalone core, a link-before-ledger crash can be reconciled only by verifying the identical existing bytes; only matching generated orphan staging hard links may then be removed. Configured preparation storage fails closed on any multi-link file to match the worker's stricter retained-root rules. No HTTP route exposes local staging paths or artifact contents.

The narrow3MF profile requires `[Content_Types].xml` and a nonempty `Metadata/plate_N.gcode` (N1..64). Members stay under `Metadata/`, `3D/`, `_rels/`, with XML/RELS/MODEL/CONFIG/JSON/GCODE/PNG/JPG/JPEG extensions. The only allowed MD5 sidecar path is exactly `Metadata/plate_N.gcode.md5`, with N1..64 and no leading zeros. It must contain exactly32 ASCII hexadecimal characters, with no newline, and match the corresponding nonempty G-code's MD5 computed during the existing64KiB streaming validation. Either hex case is accepted; native export writes uppercase. Orphan, malformed and mismatched sidecars fail. MD5 is a format compatibility checksum; the upload still requires whole-archive SHA256 and byte count. This matches native `core/PrintPackage.cpp:409` and `core/PackageVerifier.cpp:191–199`; arbitrary `.md5` files remain disallowed.

The validator rejects traversal, ambiguous/case-duplicate names, symlinks, encryption, unsupported compression, ZIP64/multipart, appended data, >4096members, >8MiB central directory, >512MiB per expanded member, >2GiB total expanded bytes, or >200:1 expansion. All member CRCs are read/checked without extracting. This validates container boundaries, **not G-code safety or H2C print compatibility**; those remain artifact/workflow/worker gates.

## Tests

```sh
python3 -B -m unittest discover \
  -s controller/server/tests -p 'test_*.py' -v
```

Tests create only temporary synthetic packages/state and local TLS certificates. They contact loopback HTTPS only, using certificate verification. No vendor software, account, real printer, or AX API is invoked. See `qualification.json` and its corresponding test log for the exact revision evidence.

The MD5-sidecar repair is qualified separately by `archive-qualification-02.json` and `archive-tests-02.txt`. The original core source, tests, documentation and receipt are preserved under `verification/core-01/`; the original `qualification.json` remains historical evidence. To repeat the additional native-archive integration regression without storing another fixture in source:

```sh
python3 -B controller/server/tests/qualified_artifact_integration.py
```

This explicit offline regression references the existing `verification/controller/benchy-right-pei-02/package/slice.gcode.3mf`, first checking its pinned815277-byte size and SHA256 `b22586491473068eb47c22a7eba2c326d8982393a94733099812b58cb2b2e26d`. It validates the archive and exercises real streaming admission into disposable private state, then removes only that temporary test state. It performs no HTTP request, helper launch, UI action, account access or printer operation. A changed/missing qualified artifact fails rather than silently substituting another file.


## Append-only Print recovery (15 October 2026)

`GET /v1/jobs/<id>` may include `recovered_print_result`, `print_observation` and `print_resolution`. These are bound evidence additions, never edits to the original unknown job. A new print cannot reuse a resolved job's stage, review or request.

`POST /v1/jobs/<id>/print-acknowledgment` requires the normal authenticated TLS connection and an exact body containing `schema_version: 1`, UUIDs `acknowledgment_id`, `controller_id`, `session_id`, `client_instance_id`, `printer_id`, `previous_job_stopped: true`, and `no_retry_confirmed: true`. It records the owner's explicit stopped-job check only when the trusted worker has a fresh terminal observation of that exact staged file. It grants no actuation permission. The same acknowledgement UUID/body is idempotent; an ambiguous transport reply is reconciled by GET.

See `../../docs/PRINT_OUTCOME_RECOVERY_20261015.md` for evidence, runtime and remaining physical acceptance.
