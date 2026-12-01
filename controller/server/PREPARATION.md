# Prepare a package without sending it

`prepare_print` opens a verified uploaded package in genuine Studio for inspection. It is a separate job kind from `print`. No route accepts a local path, an arbitrary worker command, or coordinates. Final Send, printing, home, jog and drying remain disabled in the supplied runner.

The earlier preparation contract is qualified offline by `preparation-qualification-01.json`; the server storage revision is frozen separately in `storage-qualification-01.json`. Actual package/document recognition and instance lifecycle require the root operator's separate live worker qualification. At this revision, do **not** enable preparation until the root-qualified helper includes the stage-root aggregate storage bound and verified `inspectStage` behavior. An earlier Device capture is not fresh evidence when multiple Studio instances make present selection ambiguous.

## HTTP and native client contract

All routes retain the existing bearer authentication, strict HTTPS requirements, request limits and fixed public errors. `GET /v1/status` adds the boolean `capabilities.prepare_print`, false by default. The existing `api_version` remains1; clients must handle unavailable capabilities safely.

Submit through `POST /v1/jobs`:

```json
{
  "id": "fresh job UUID retained by the client",
  "controller_id": "current persistent controller UUID",
  "session_id": "current boot session UUID",
  "kind": "prepare_print",
  "printer_id": "exact currently selected controller printer ID",
  "artifact_id": "previously admitted artifact UUID",
  "parameters": {
    "plate_index": 1,
    "artifact_sha256": "the admitted lowercase SHA256",
    "artifact_byte_count": 815277
  }
}
```

The selected printer observation and worker must be fresh at admission and again before Open. Preparation does not require idle or proven Cloud connectivity because it performs no printer action. SHA256, byte count and requested plate must match the immutable artifact ledger. `plate_index` is a requested package plate; package-open evidence does not verify that plate is selected in Studio.

Responses remain `201 {job}` for a new job and `200 {job}` for the exact original raw body and UUID, with existing job fields unchanged. Changed content under the same UUID returns409. Default/no-worker/unqualified/stale selection returns409 without queuing. The durable sequence is accepted → awaiting_execution → running before potential Open → succeeded/failed/uncertain. Unknown outcomes remain uncertain, and replaying the original submission returns that state without queuing Open or inspection.

Only these preparation success evidence values are allowed:

- `package_opened`: retained staged-file integrity and the exact generated document title bound to a verified official app instance were observed. This does not establish Preview, selected plate, mapping, final review, or printer acceptance.
- `print_review_observed`: the same bindings plus verified preview/review presentation. The current worker does not claim this evidence.

Both require exactly this `job.result.details` shape, with all identifiers/counts matching the persisted job and artifact:

```json
{
  "artifact_id": "the job's artifact UUID",
  "artifact_sha256": "the job's admitted SHA256",
  "artifact_byte_count": 815277,
  "requested_plate_index": 1,
  "stage_request_id": "exactly the original job UUID",
  "printer_id": "the original selected printer ID",
  "send_performed": false,
  "review_presented": false
}
```

`review_presented` is true only with `print_review_observed`. The printer ID preserves preparation's original admission target; it does not claim that inspection reselected a printer. Integer fields are JSON integers, not floats or booleans. No staged filename, filesystem path, screenshot or raw OCR enters the public receipt. All other commands now also enforce evidence by kind: refresh accepts only `status_observed`; print only `printer_acceptance_confirmed` or `printer_execution_observed`; physical commands allow `ui_action_confirmed` or those printer evidence values. A UI Send click cannot complete a print job successfully.

## Explicit inspection of an uncertain preparation

After an ambiguous initial POST, the client first reconciles the submitted UUID through existing GET; it must not invent another UUID or repeat Open. For a known `uncertain` preparation, explicitly request inspection with `POST /v1/jobs/{same UUID}/reconcile` and exactly:

```json
{
  "controller_id": "current controller UUID",
  "session_id": "current boot session UUID",
  "printer_id": "the persisted preparation job's printer ID"
}
```

The current controller/session, persisted printer, and configured adapter printer must match. `202 {job}` schedules one bounded read-only inspection; state remains uncertain while it runs. `200 {job}` returns an already succeeded preparation without additional work. Unknown job returns404. Unsupported job kind, non-uncertain state, unavailable adapter, wrong context/target, or another pending inspection returns409. Duplicate requests for the pending same ID coalesce. One inspection can run at a time, and no job Open dispatch overlaps it.

Poll existing `GET /v1/jobs/{same UUID}`. Inspection either leaves the job uncertain with fixed `error.code: stage_reconciliation_unverified`, or updates that same job to succeeded with the exact bound preparation evidence above. It never changes an uncertain job to failed: not seeing a document does not prove earlier Open never occurred. Physical actions and print have no such reconciliation route. Pending inspection requests are not replayed on restart; the client can explicitly request a fresh inspection after reading current state. Old inspection claims expire and adapter replacement invalidates them.

Inspection deliberately does not require a fresh Device pane: Open may have changed the current view or created a separately discoverable official instance. It binds the original persisted job/artifact and configured target without claiming a fresh printer report. This exemption cannot authorize another Open. New preparation still requires a fresh qualified current target.

The executable DTO fixture [preparation contract tests](tests/test_preparation.py) was generated from the actual service with synthetic private state. It contains submit, uncertain, queued-inspection, unverified-inspection and verified-package-opened responses for native client tests.

## Qualified worker configuration and exact dispatch

The default core server still starts no worker. The normal five-field worker configuration documented in `SUPERVISOR.md` still allows only read-only refresh. After live qualification, the root operator may explicitly add both:

```json
{
  "prepare_print_qualified": true,
  "stage_root": "/canonical/private/directory/for-retained-attempts"
}
```

The stage root must already exist, canonical, current-user-owned and0700, separate from artifacts. The adapter supplies `--artifact-root` from the actual private server artifact store and `--stage-root` from this trusted config; neither is HTTP input. It still pins the final wrapped helper's SHA256 before each request. Root must update that pin after qualified helper changes. The flag alone cannot advertise capability: fresh qualified Device evidence and worker support for both `stagePackage` and `inspectStage` with `uiPreparationConfigured:true` are also required.

The optional trusted local fields `storage_budget_bytes` and `free_space_reserve_bytes` default to4294967296 (4GiB) and536870912 (512MiB). They must be JSON integers, with budget1..9223372036854775807 and reserve0..9223372036854775807; booleans/floats/strings are rejected. The adapter supplies the same policy to the helper through `--storage-budget-bytes` and `--free-space-reserve-bytes`. HTTP requests cannot change these values. The original five-field configuration keeps read-only refresh with the default artifact-store budget.

The server rescans the artifact and stage roots at startup and before each new allocation, using the shared stage-root `.storage-budget.lock`. Both roots must be canonical, private0700 directories on the same filesystem, neither containing the other. Scans reject symlinks, special files, foreign ownership, regular-file modes other than0400/0600, multi-link files, files over1GiB, more than10000 combined entries, and nesting beyond32 directory levels. Actual regular-file sizes count regardless of the ledger: retained packages, partial or failed copies, and diagnostic captures all consume the same total. A restart neither resets usage nor deletes old attempts. If a lowered trusted quota is below known retained usage, authenticated job reads and no-write same-ID inspection remain available; every positive allocation is rejected. Unsafe retained roots/files still fail closed at startup.

The lock is an owner-private0600, no-follow, single-link regular file. Exclusive nonblocking POSIX `flock` protects scan/reservation through copying or uploading, fsync, immutable admission, and current-upload temporary cleanup. A held lock rejects new work instead of waiting indefinitely. Duplicate artifact uploads reserve their full temporary bytes too. Before a write, available filesystem bytes must cover that allocation plus the configured reserve. Budget or free-space rejection returns a fixed507 storage error, and contention returns409. Unexpected disk-full I/O returns a fixed storage failure. Only the current upload temporary may be cleaned automatically; unresolved worker attempts/captures stay retained. An interrupted artifact hardlink commit in configured preparation roots fails closed; the standalone core retains its prior verified artifact-only recovery path.

After a durable claim and running record, the adapter invokes `stagePackage` exactly once with the job UUID, canonical private artifact path, and `parameters:{artifactId,artifactSHA256,artifactBytes}` from the ledger. Worker preparation verifies and retains its unique immutable copy. An Open-delivered response remains uncertain. Known pre-Open rejection may fail; `duplicateStageAttempt` remains uncertain because an earlier Open may have occurred.

Reconciliation invokes only `inspectStage`, with the **same** request UUID and artifact metadata. It supplies no artifact path, printer ID, screenshot flag, Open instruction, or arbitrary arguments. Success requires matching retained file SHA/count/filename, `stagedFileVerified`, `uniqueDocumentTitleVerified`, `instanceBindingVerified`, an approved title/retained-lease binding basis, `sendImplemented:false`, and `openRequestDelivered:false`. The current inspector's timing-only/window-only observations remain uncertain. No automatic app retirement or cleanup is implemented; retained attempt lifetimes and official app instances remain under the root operator's qualified lifecycle policy.

## Verification and preserved evidence

```sh
python3 -B -m unittest discover \
  -s controller/server/tests -p 'test_*.py' -v
```

Tests cover preparation freshness without idle/Cloud inference, exact artifact/plate binding, evidence restrictions, durable running-before-Open, explicit inspection only, wrong session/target, retained uncertainty, restart without replay, stale claims and adapter replacement, strict stage identity, and authenticated loopback HTTPS responses. They use synthetic helpers and packages, never genuine Studio or a printer. The complete pre-change core/adapter snapshot is preserved under `verification/prepare-parent/` with a hash manifest; earlier receipts remain historical evidence.

`storage-qualification-01.json` and `storage-tests-01.txt` record the server aggregate-storage revision and its source freeze. Storage tests add combined artifact/stage/capture accounting, failed-copy and restart retention, temporary space for duplicate uploads, exact free-reserve boundary, disk-full fsync cleanup, concurrent and cross-process POSIX lock contention, unsafe roots/entries/locks, and trusted-only policy arguments. This offline receipt does not qualify package recognition, `inspectStage`, app ownership/lifecycle, or preparation enablement against genuine Studio.
