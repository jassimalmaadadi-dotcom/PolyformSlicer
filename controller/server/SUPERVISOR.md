# Explicit Studio worker adapter

The original server entrypoint remains unchanged and enables no worker. The separate `supervised_server` entrypoint opts into the genuine signed-Studio inspection helper. Importing either module starts no subprocess or network listener. Qualification here uses synthetic helpers only; the root operator owns live Studio/UI qualification and execution.

Run from the repository root after the root operator has qualified the final wrapped helper. Its pinned hash must be the final executable **after** wrapper signing, not the Swift build product hash. The worker itself checks the exact running Studio app path, bundle identity, signing team and process identity; the supervisor never launches Studio or a shell.

Create a private regular file, owned by the current user with mode `0600`, containing exactly these JSON fields:

```json
{
  "executable": "/canonical/absolute/StudioControllerWorker.app/Contents/MacOS/studio-ax-worker",
  "application": "/canonical/absolute/BambuStudio.app",
  "executable_sha256": "64 lowercase hexadecimal digits of the qualified wrapped executable",
  "printer_id": "the stable controller-local identifier used by the iPad client",
  "printer_label": "the exact selected-printer label qualified in Studio"
}
```

Keep this file in the same private `0700` configuration directory as the existing controller configuration. No account password, access code, cloud token, or vendor signing material belongs in this file. The printer ID is a controller-local binding, not an inferred device serial. Both paths must be canonical absolute paths without symlinks. The helper must be a regular executable, owned by the current user or root, not writable by group or others; its SHA-256 is checked before every invocation. This assumes a trusted local account and helper build directory; it is not an isolation boundary against another process running as that same account.

Stop the existing server before using the same ledger. The exclusive state lock refuses concurrent controller processes. Restart conservatively marks old queued work failed and claimed/running work uncertain; nothing is replayed.

```sh
PYTHONPATH=native python3 -m controller.server.supervised_server \
  --config /ABS/PRIVATE/controller/config.json \
  --worker-config /ABS/PRIVATE/controller/worker.json \
  --state /ABS/PRIVATE/controller/state \
  --cert /ABS/PRIVATE/controller/server-cert.pem \
  --key /ABS/PRIVATE/controller/server-key.pem \
  --bind 127.0.0.1 --port 9443
```

Only the root operator may run this command against the genuine helper in the current task. The command does not install a launch agent or enable unattended startup. For an explicitly authorized LAN prototype, supply the Mac's specific LAN interface address and retain normal HTTPS anchor and hostname validation on the client. Do not disable certificate validation. All existing bearer/authentication, archive, persistence and idempotency rules in `README.md` remain unchanged.

The background adapter serializes requests, observes at most once per five seconds after the prior observation ends, and checks pending jobs between observations. Each request gets a fresh process, one bounded NDJSON request, then EOF. The original configuration passes only `--application-path` and the configured app path. The explicitly qualified preparation configuration additionally passes trusted artifact/stage roots and the matching storage-budget/free-reserve flags described in `PREPARATION.md`; no HTTP request field becomes a command-line argument. Environment inheritance is limited, and dynamic-library injection variables are excluded. The request limit is 16 KiB; stdout 64 KiB; discarded stderr 16 KiB; request deadline 15 seconds using a monotonic clock. Cancellation kills the owned subprocess group, including descendants retaining pipes. The adapter never retries a failed request automatically as the same job. A later periodic inspection is a new read-only observation.

## Exact publication and execution policy

The current decoder accepts the qualified worker's `deviceInspection` only when all of these checks pass:

- `sceneVerified`, `selectedPrinterVerified`, `onlineVerified` and `noConnectionErrorBannerVerified` are true, the selected label exactly equals configuration, and `onlineEvidence` is `studioReportedWeakSignal`.
- `capturedAt` is within the existing 30-second observation window (at most five seconds in the future), with a valid snapshot UUID.
- `phaseIsSubmissionAcceptance`, `cloudConnectionVerified`, `idleVerified` and payload `mutationsEnabled` are false.
- The Device result contains the six original kinds, or those six plus `prepare_print:false`, with only `refresh_status` true. Preparation capability is composed separately from explicit configuration and qualified worker support.

The online signal is evidence that the genuine Studio UI reports its selected device online. It is not independent printer reachability, proof of the Cloud route, or a timestamp for telemetry received from the printer. The qualified helper owns image/layout/glyph/error-state recognition; an unrecognized scene or signal keeps the adapter unavailable.

The HTTP printer snapshot uses `state: finished` only when the observed previous-job panel explicitly says finished; every other panel phase maps to `unknown`. This never establishes idle or acceptance of a new job. `cloud_connected` stays null. `observed_at` is **the screenshot capture time**, not the printer's report time. Temperature OCR and AMS card positions are not promoted into the frozen HTTP schema or physical AMS identity. No raw screenshot, OCR text, selected label, or process stderr is copied into a job result.

Only `refresh_status` is enabled with the original five-field worker configuration. The later optional preparation contract is documented in `PREPARATION.md`; it remains disabled pending live qualification. Its request is `{version:1,requestId:<job UUID>,command:'refresh_status',printerId:<bound ID>,parameters:{},expectedPrinterLabel:<exact label>}`. The ledger claims it and marks it running before dispatch. A correlated response must independently pass the same current Device inspection decoder and carry `evidence: status_observed`. Completion retains only evidence and `{observation_kind:'studio_ui_capture',printer_report_time_verified:false,observed_at,snapshot_id}`. Failed re-observation removes advertised capabilities and selection. `succeeded` means that this UI observation completed, not that printing started or finished.

All jog, home, drying and print capabilities remain false. `WorkerSupervisor` has an internal explicit qualified-command policy for a future reviewed adapter; the supplied executable exposes no flag that enables actuation. Any future action integration must add independent target/action/Cloud/idle checks and define its specific evidence contract before enabling it. Current claim/dispatch code preserves a durable running record before a possible UI event, known pre-action rejection as failed, and transport loss after possible action as uncertain, without replay. Synthetic tests exercise that future failure boundary without performing real actions.

## Offline qualification

```sh
PYTHONPATH=native python3 -m unittest discover \
  -s native/controller/server/tests -p 'test_*.py' -v
```

The tests create temporary private synthetic executable scripts and a dummy app directory. They never invoke the genuine helper, access Studio, touch an account, or contact a printer. HTTP tests use only a temporary loopback TLS server and generated test certificate. `supervisor-qualification-02.json` records the prior read-only adapter. `preparation-qualification-01.json` binds the prior preparation contract; pre-change sources are retained under `verification/prepare-parent/`. `storage-qualification-01.json` binds the current aggregate-storage revision, trusted policy arguments and pre-Open storage rejection handling. The decoder retains the root-qualified worker's exact `studioReportedWeakSignal` enum; other signal claims remain rejected. Prior core and supervisor receipts are preserved, with changed revision-one files retained under `verification/supervisor-01/`.
