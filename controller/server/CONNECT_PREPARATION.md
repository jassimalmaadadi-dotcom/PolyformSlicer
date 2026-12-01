# Explicit Connect observation and package preparation

This adapter is preparation plumbing only. It does not enable a private config,
start a listener, launch Connect, sign in, submit a print, or qualify mapping,
idle, Cloud state, vendor acceptance or physical completion. Studio remains the
default adapter and its argv/protocol stays unchanged.

The owner-private worker config may explicitly contain `adapter: "connect"` and
`expectedPrinterSerial`. The latter is a literal configured identity, validated
as 10–32 uppercase letters/digits; it must never be printed or logged. It is sent
only in bounded worker stdin JSON, never argv. Existing private-file owner/mode/
link/size checks apply. Studio configs cannot contain this unused serial field.
Existing `prepare_print_qualified: true` plus `stage_root` remains the separate
trusted preparation opt-in; the new adapter mode alone permits only qualified
read-only refresh. This source change does not create or alter that config.

`WorkerProcess(adapter="connect")` adds exactly `--adapter connect` to the fixed
worker CLI. Connect transport permits only capabilities, inspectConnectAbout,
stagePackage, and inspectStage; print, movement, drying and generic diagnostics
cannot reach it. Signature/executable hash and private staging-root checks remain.

## Identity and public readiness

Refresh calls capabilities, then inspectConnectAbout with configured expected
serial and no screenshot save. A normal correlated WorkerResponse v1 envelope
is required by the existing transport. The identity result must contain:

- evidence connect_device_identity_observed; exact adapter ID
  com.bambulab.bambu-connect/version 2.5.0-beta.15;
- positive integer processID, finite positive kernel processStartedAt not after
  observation time, fresh timezone-bearing observedAt (at most 30 seconds old,
  at most five seconds in the future);
- targetIdentityVerified true and deviceIdentity with H2C model, SHA-256 matching
  the configured serial, four two-digit firmware components, and validated
  accessory model/firmware lists;
- physicalCapabilities/artifactVerified/mappingQualified false and integer
  printerCommandsExecuted zero.

The controller publishes target identity freshness with state unknown and
cloud_connected null. This is a public About UI observation, not printer report
time or proof of idle/Cloud. Only refresh_status and explicitly qualified,
worker-supported prepare_print may be published. Worker advertisement cannot
enable any other command. Publication contains neither the literal serial nor
raw About/account content.

## Import and original-attempt inspection

Preparation uses the existing immutable uploaded artifact, bounded private stage
roots, same job UUID, and durable running transition before possible import.
Connect stagePackage delivery is always uncertain. Even a successful-looking
initial reply cannot claim package_opened. There is no automatic reimport.

Same-ID reconciliation calls inspectStage with only the original bound artifact
parameters and configured serial. It can return package_opened only when the
trusted worker reports the retained durable import attempt, same signed PID/kernel
start, unchanged staged bytes/hash, exact unique stage UUID filename in the public
Print scene, and retained package-summary comparison. These worker-side facts
must be independently qualified; this server does not infer them from timing or
Connect's constant window title.

The result has fresh pinned adapter/process metadata, evidence package_opened,
mutationsEnabled/physicalCapabilities/mappingQualified false, artifactVerified
true, and packageStage
with exact artifactID/artifactSHA256/artifactBytes, exact
stage-<job UUID>.gcode.3mf, and candidateBasis
connectImportAttemptAndUniqueFilenameSummary. It requires stagedFileVerified,
uniqueImportedFilenameVerified, instanceBindingVerified and packageSummaryVerified
true; openRequestDelivered/sendImplemented/previewVerified/reviewPresented/
acceptanceConfirmed false. uniqueDocumentTitleVerified is forbidden in this path.
If a prior verified identity process binding is cached, the process must match it.

If About disappears after import, public readiness is cleared. A prior process
binding can remain solely for original-attempt read-only inspection; strict fresh
process/attempt/file/summary evidence is still required and no readiness is
restored by reconciliation. After server restart, the cache may be empty while
About is absent from the original Print scene. Only the pinned worker's full
qualified same-ID inspection proof can then recover the retained attempt: the
worker independently requires its durable original dispatch process/artifact
record, and all server version/process/freshness/field checks still apply. This
does not create a new cache binding or publish readiness. Unknown/mismatched evidence
keeps preparation uncertain. This is separate from the immutable print-review
ledger; it publishes no trusted hardware/material review and cannot clear an
uncertain physical start or qualify print success.
