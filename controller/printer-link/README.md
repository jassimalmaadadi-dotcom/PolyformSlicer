# Studio printer link (Mac print sender)

`studio-printer-link` is the controller's only process that holds the printer
access code. For one print job it opens a verified MQTT 8883 session to the
paired printer, uploads the staged artifact over implicit FTPS to the USB
stick, publishes Bambu's `project_file` command once, classifies the reply and
watches for the start. It is a port of the iPad's verified
`StudioLANPrint.start` flow (spec `remote-plan.md` sections 1C, 1D, 2, 4).
For current deployment and physical acceptance evidence, consult the dated
project review. A packaged candidate by itself does not establish either.

## Build and test

```sh
cd controller/printer-link
xcrun swift build -j 1 && xcrun swift test -j 1
PYTHONDONTWRITEBYTECODE=1 python3 -I -B generate_sources.py --check
STUDIO_RELAY_HOST=relay.example.test bash build.sh
```

`build.sh` accepts `STUDIO_PRINTER_LINK_SCRATCH` and
`STUDIO_PRINTER_LINK_APP_OUTPUT`. Both must be canonical absolute paths outside existing application bundles; the app output must be a new `StudioPrinterLink.app`,
separate from scratch. Existing scratch is reusable; an existing output is
refused before compilation and never deleted or replaced. Defaults preserve
`.build` and `build/StudioPrinterLink.app` below this package. Both SwiftPM
invocations use the same explicit scratch/configuration. For example, choose
unique owner-approved staging output and a reusable SSD scratch path, set the
variables, then invoke `JOBS=1 bash build.sh` with the intended relay hostname. This does not authorize
signing, enrollment or activation. Dependency availability must be checked
before an offline run; `--force-resolved-versions` pins versions but is not a
network-denial policy.

The Release build maps checkout and SwiftPM scratch paths in compiled sources
and discards linker debug information and compiler-local runtime search paths
before signing. Offline runtime staging
keeps Python source and standalone bytecode, and omits redundant bytecode caches.

`build.sh` never signs, installs, launches or reads credentials. Signing (same
Apple Development identity as the reader, explicit `--identifier
org.polyform.Studio.ControllerPrinterLink`, then `codesign --verify --deep
--strict`), installation and pinning are separate reviewed steps.


## Polyform Slicer Companion v0.1 Beta

For an existing installation using the former default app filename, apply the signed release bundle with its distributed name, `Polyform Slicer Companion.app`, using the Companion updater. The updater moves the installed app to the new name and rebinds the launch agents and saved setup in one recoverable transaction. Custom installation names retain their path.

Design: `companion-mom-easy-20261114/DESIGN.md` (owner notes). Opening the app
in `/Applications` or `~/Applications` gets an identity and its own relay route
by itself (`fresh_install --action prepare-identity`, `CompanionRelayEnrollment`)
and shows a 6-digit code. Nothing on the Mac asks for a printer, a code or a
file. Polyform Slicer on iPhone or iPad uses that same six-digit code or scans the QR
on the Mac. The devices must be on the same local network during pairing.
The mobile app pairs with pairing protocol v3 (`StudioPairingServerV3.swift`,
`StudioPairingHandoff.swift`, shared byte for byte with the iPad; golden
vectors in `tests/fixtures/pairing/code-pairing-v3`) and hands over its printer. The Mac
tries the access code with the printer itself (`CompanionPrinterCheck`), saves
or replaces its own Keychain item, then runs `prepare-printer` + `activate`,
`retarget` (printer switch, with rotate) or a service restart, and sends the
same `studio_setup` bundle as before. On an already set-up Mac, the status
window shows local and non-local access. Select **Pair a device** to add
another iPhone or iPad. `CompanionSetupFlow` owns the state machine and
`CompanionSetupWindow` renders its screens.

QA pictures of every screen use the bundled light and dark setup marks. Package the DEBUG app first and create a fresh output directory. The harness renders synthetic data offscreen.

```sh
build/StudioPrinterLink.app/Contents/MacOS/studio-printer-link --setup-snapshots /absolute/new/folder
```

The sections below describe the 1.0.x window and remain for the managed/QA paths.

## Mac setup and one-file iPad handoff

Opening the signed app normally (or the existing `--enroll-credential` entry)
shows **Studio Companion**. Its window selects the managed setup, saves an
access code, and exports one **Studio Setup.json** for the iPad. The stdin
helper interface and `--check-installation` remain unchanged.

Saving is create-only. An existing exact service/account item is preserved and
not read by Save. A newly added item is read back to verify this app's access.
Only an explicit Export reads an existing item, from this helper's own
`org.polyform.Studio.controller-print` service and selected serial SHA-256
account. Opening the window and choosing a setup file do not read Keychain.

This is a handoff for an **already installed managed controller and configured
remote relay**, not a fresh-Mac installer or relay provisioner. No setup action
starts a service, changes controller authority, connects to the printer, or
sends a command. Those prerequisites remain an installation task; the window
states this and does not claim connectivity or printer readiness.

The installation owner prepares a descriptor from two explicitly selected
paths after installing/sealing the final signed helper:

```sh
python3 -I -B controller/prepare_setup_context.py \
  --manifest /absolute/managed/private/manifest.json \
  --remote-pairing '/absolute/private/Studio Remote Pairing.json' \
  --output /absolute/new-private-setup-directory
```

The new directory is 0700 and its **Studio Companion Setup.json** is 0600.
This descriptor contains selected paths, SHA-256 seals, public identity and
printer metadata; it contains no access code, bearer token or relay secret.
The preparer reads only the selected manifest, controller config, worker
config, public certificate, remote pairing and helper executable. It never
reads a database, private TLS key, grants or Keychain; it does not discover
installations, verify all manifest authority, or replace deployment admission.
Preparing and exporting both reject changed seals and identity mismatches.

For a managed installation, the packaging owner may set
`STUDIO_PRINTER_LINK_SETUP_CONTEXT` to that planned absolute descriptor path.
Only the path is stored in Info.plist; it can be fixed before signing, then the
descriptor is prepared after the final installation's executable is sealed.
Alternatively, copy an already packaged candidate without changing the original:

```sh
python3 -I -B controller/stage_companion_setup.py stage-app \
  --app /absolute/candidate/StudioPrinterLink.app \
  --output /absolute/new-inactive-candidate \
  --context '/absolute/new-private-setup/Studio Companion Setup.json'
# Packaging owner now signs/verifies the copied app and seals that final exact
# app path/hash in the selected managed installation. No activation is needed.
python3 -I -B controller/stage_companion_setup.py finalize \
  --app /absolute/new-inactive-candidate/StudioPrinterLink.app \
  --manifest /absolute/managed/private/manifest.json \
  --remote-pairing '/absolute/private/Studio Remote Pairing.json'
```

The staged copy deliberately requires new signing. Finalization does not sign
or independently certify the signature; it verifies the selected managed hash
and exact executable path. Signing after finalization would invalidate its
hash and require a new descriptor. Use the final installation path in the
managed seal; moving the app later invalidates the descriptor.

Without that metadata the user chooses the descriptor explicitly. Moving or
updating this installed helper requires a newly prepared descriptor, since
export checks the exact running executable path and SHA-256.

Export rechecks the selected installation, then retrieves the exact own item.
It emits the iPad's closed `studio_setup` schema with printer, local Mac pairing
and remote pairing bound to the same printer and controller. Output is bounded
at 196608 bytes, mode 0600, and created exclusively: no replacement or symlink
following. A partial failed output remains for inspection, and a retry must use
a new filename. The user can AirDrop the private file and open it in Studio's
setup to review and Connect; it includes credentials and must remain private.

Offline coverage: `CompanionSetupTests`, the existing `EnrollmentTests`, and
`controller/tests/test_prepare_setup_context.py` use synthetic source files and
injected credential readers. They must be qualified before shipping, alongside
visual inspection of the regular AppKit window, icon and keyboard navigation.

## Shared sources (byte-for-byte)

`generate_sources.py --refresh` copies, and `--check` verifies against
`source-manifest.json`: `StudioProjectFile.swift`, `StudioMQTTCodec.swift`,
`StudioPrinterTrust.swift`, `StudioPrinterCertificatePolicy.swift` (into
`Sources/StudioPrinterLinkCore/Generated/`) and the pinned vendor anchors
(`Resources/printer.cer`). It also freezes a tree digest of
`Packages/PrinterFileTransfer` (Package.swift, Package.resolved, Sources,
Binary) and checks that this package's `Package.resolved` pins equal the
reviewed `Packages/PrinterFileTransfer/Package.resolved`. iPad files that need SwiftUI or
app state (`StudioLANPrint`, `StudioDeviceStore`, `StudioLANConnection`) are
not copied; their logic is ported in `PrintLinkEngine`, `PrinterSession` and
`PrinterReport` with line references.

## Interface

```text
studio-printer-link --config-fd N
```

Config: inherited anonymous pipe, UTF-8 JSON, at most 4096 bytes, exact keys
`printer_host` (RFC 1918 IPv4 literal only), `serial`, `keychain_service`
(`org.polyform.Studio.controller-print`, optionally `.<staging-suffix>`),
`artifacts_root` (absolute, real, owner-only-writable directory). No secret is
ever in argv, env or config. The access code is read from the helper's own
generic-password item (service above, account = lowercase SHA-256 of the
serial) with `kSecUseAuthenticationUIFail`: a missing, locked or ACL-denied
item fails closed without a prompt.

NDJSON in (stdin, lines up to 64 KiB) and out (stdout); nothing on stderr.

| in | |
|---|---|
| `start` | `job_id, artifact_path, artifact_sha256, artifact_byte_count, plate_index, project{task_name, options{bed_leveling, flow_calibration, nozzle_offset_calibration, timelapse, use_ams}, mapping{ams_mapping, ams_mapping2, nozzle_mapping?}}` |
| `send` | `job_id, token` (the one-time go) |
| `nozzle_mapping` | `request_id, body` (read-only `get_auto_nozzle_mapping`, body keys as the bridge allows) |
| `control`, `send_control` | phase 2 hook: answered with `error{request_id, code: control_unsupported}` |
| `shutdown` | also on stdin EOF, SIGTERM, SIGINT |

| out | |
|---|---|
| `started{version, credential: ok\|unavailable}` | after config and both trust anchors verified |
| `upload_progress{job_id, confirmed_bytes}` | at most every 0.5 s, plus the total |
| `ready{job_id, token, printer_file, report_age_ms}` | upload done, same session, fresh idle report |
| `not_sent{job_id, stage: preflight\|upload\|command, code}` | nothing was published |
| `result{job_id, outcome: sent\|refused\|unknown, err_code, reason}` | after the one publish |
| `watch{job_id, state: preparing\|printing\|attention\|unconfirmed}` | start watch (25 min) |
| `nozzle_mapping{request_id, reply}` / `error{request_id?, code}` | as the bridge |

Job steps: artifact check (direct child of `artifacts_root`, regular, owner,
mode 0400, declared size) -> Keychain read -> session (or reuse) + pushall ->
fresh push_status with `gcode_state` IDLE/FINISH/FAILED -> AMS mapping rule of
`bridge_print.check_mapping_against_printer` -> re-hash via
`ImmutablePrintPackage` -> FTPS upload bound to this session's verified chain
-> pushall, same session, fresh idle -> `ready`. A matching go within 10 s is
re-checked (same session, report younger than 5 s, idle) and then
`project_file` is handed to the transport once. The reply is classified as
`StudioLANPrint.swift:194-208`; 20 s silence, a dropped session or anything
unclear is `unknown`. A wrong token ends the job (`go_rejected`); a late,
repeated or unknown go publishes nothing. Once handed to the transport a job
can only end with `result`, never `not_sent`. The session closes after 120 s
without a job or query.

The start watch follows the iPad's rules (`StudioLANStartWatch`) on evidence
from after the printer's answer only: a pushall is sent on `sent`, and a field
counts only if a report after the answer (or any report of a reconnected
session) carried it. `printing`/`attention` need the upload's marker in
`gcode_file`, plus either a print_error new since the publish (attention) or a
state the printer moved to after the publish (PAUSE/FAILED attention,
RUNNING/FINISH printing). A new task name alone is only a `preparing` hint.


## Inactive staging and local readiness

`controller.installation.inspect_printer_link_bundle` inventories the complete
app without executing it. After the final signature is independently verified,
pass its exact `bundle_sha256` to `stage_printer_link` for an existing inactive
schema-4 staging copy. This copies and seals the whole bundle and both vendor
anchors, and adds `lan_print.enabled:false` only. It does not open a ledger,
read credentials, start a helper or grant print authority. Existing routes are
never replaced. Do not sign or otherwise mutate a bundle after recording its
tree digest; a changed signature requires a newly reviewed digest.

Run the copied helper with **only** `--check-installation` for a zero-input
local check. It validates the Apple-signed helper identity and both trust
resources with network signature fetching disabled. Output states
`ready_for_enrollment`, not credential readiness or printer reachability.
No Keychain item, printer connection or print runtime is used.

## Explicit owner credential enrollment

After the final helper is placed and signed, the owner may open that exact
app normally (no arguments), or launch it with **only** `--enroll-credential`.
The app is named **Polyform Slicer Companion**. A native dialog asks for the paired
printer's serial and access code twice using secure fields. Secrets are never
arguments, environment values, files or logs. The helper creates its own
`org.polyform.Studio.controller-print` generic-password item under the serial
hash; the access ACL defaults to the signed creating application. It never
reads another application's or the report reader's credential and never
updates/deletes an existing item. Duplicate items are left intact for separate
local review in Keychain Access. Successful creation is checked once using the
normal noninteractive lookup; a failed check is reported without deleting the
saved item.

Enrollment does not connect to the printer, change controller configuration or
start a print. An already configured runtime checks its own Keychain availability
every ten seconds while idle and reports only changed readiness; saving the code
therefore needs no runtime restart and never replays a job. Enrollment is separate
from `--check-installation` and unreachable through the NDJSON server protocol.
Activation and a later separately authorized real print remain distinct steps.
The temporary UI/Data
buffers are cleared on exit, but Swift/AppKit may retain copies until released;
this is not a promise of complete process-memory zeroization.

## Customer release packaging

Build the reviewed PrinterOpenSSL framework with `python3 scripts/build-printer-openssl.py --jobs 1` from the source root. Set `STUDIO_RELAY_HOST` to your public deployment hostname. Run `controller/printer-link/build.sh` with `STUDIO_PRINTER_LINK_CONFIGURATION=release` and fresh absolute `STUDIO_PRINTER_LINK_APP_OUTPUT` and `STUDIO_PRINTER_LINK_SCRATCH` paths. The app output must end in `StudioPrinterLink.app`.

Build 23 uses a relocatable Apple silicon CPython 3.13.18 runtime with OpenSSL 3.5.9 and the wheels pinned in `controller/requirements-macos-runtime.txt`. The interpreter resides at `bin/python3.13` below the runtime root. The stage checks exercise the relocated standard library, package imports and dynamic-library dependencies. Run these commands from the repository root, supplying the paths and Developer ID identity for your build.

~~~sh
python3.12 controller/printer-link/package_release.py --app "$STUDIO_PRINTER_LINK_APP_OUTPUT" \
  --python-payload "$COMPANION_PYTHON_PAYLOAD" --identity "$DEVELOPER_ID_APPLICATION" \
  --team "$DEVELOPER_TEAM_ID" --output "$COMPANION_RELEASE_OUTPUT"
xcrun notarytool submit "$COMPANION_RELEASE_OUTPUT/notarization-input.zip" \
  --keychain-profile "$NOTARY_PROFILE" --wait
~~~

After Apple accepts the submission, staple the ticket to the signed app, archive it, then extract and verify the customer copy. Run these commands with a new extraction directory.

~~~sh
companion_app="$COMPANION_RELEASE_OUTPUT/staged/Polyform Slicer Companion.app"
download="$COMPANION_RELEASE_OUTPUT/Polyform-Slicer-Companion-macOS-arm64-build26.zip"
xcrun stapler staple "$companion_app"
ditto -c -k --norsrc --keepParent "$companion_app" "$download"
ditto -x -k "$download" "$COMPANION_RELEASE_OUTPUT/verify"
extracted="$COMPANION_RELEASE_OUTPUT/verify/Polyform Slicer Companion.app"
xcrun stapler validate "$extracted"
codesign --verify --deep --strict "$extracted"
spctl --assess --type execute --verbose=4 "$extracted"
"$extracted/Contents/MacOS/studio-printer-link" --check-installation
~~~

The notarization service needs the exact signed package. An Xcode export that re-signs the runtime binaries changes the file hashes in the sealed manifest. Build 23 uses Xcode to submit the unchanged signed ZIP as a nested payload, then validated the ticket on the extracted customer app.
