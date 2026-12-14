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

Build 31 is a separate numbered app for Apple silicon Macs. The reviewed customer update keeps the path recorded by your original installation, including custom names. See [Updating a paired Mac](#updating-a-paired-mac).

Opening the app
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

Use a relocatable Apple silicon CPython 3.13.18 runtime with OpenSSL 3.5.9 and the wheels pinned in `controller/requirements-macos-runtime.txt`. The interpreter resides at `bin/python3.13` below the runtime root. The stage checks exercise the relocated standard library, package imports and dynamic-library dependencies. The packaging script rejects stale bundle metadata, setup contexts and reserved test hosts before signing. Check the relay hostname against the approved deployment separately.

Run the metadata and update tests from the repository root before signing.

~~~sh
python3.12 -B -m unittest controller.tests.test_companion_beta_metadata controller.tests.test_fresh_update \
  controller.tests.test_fresh_night controller.tests.test_mac_update controller.tests.test_update_feed
~~~

Supply the runtime paths and Developer ID identity for the build.

~~~sh
python3.12 controller/printer-link/package_release.py --app "$STUDIO_PRINTER_LINK_APP_OUTPUT" \
  --python-payload "$COMPANION_PYTHON_PAYLOAD" --identity "$DEVELOPER_ID_APPLICATION" \
  --team "$DEVELOPER_TEAM_ID" --output "$COMPANION_RELEASE_OUTPUT"
xcrun notarytool submit "$COMPANION_RELEASE_OUTPUT/notarization-input.zip" \
  --keychain-profile "$NOTARY_PROFILE" --wait
~~~

After Apple accepts the submission, staple the ticket to the signed app, archive it, then extract and verify the customer copy. Run these commands with a new extraction directory.

~~~sh
companion_app="$COMPANION_RELEASE_OUTPUT/staged/Polyform Slicer Companion 31.app"
download="$COMPANION_RELEASE_OUTPUT/Polyform-Slicer-Companion-macOS-arm64-build31.zip"
xcrun stapler staple "$companion_app"
ditto -c -k --norsrc --keepParent "$companion_app" "$download"
ditto -x -k "$download" "$COMPANION_RELEASE_OUTPUT/verify"
extracted="$COMPANION_RELEASE_OUTPUT/verify/Polyform Slicer Companion 31.app"
xcrun stapler validate "$extracted"
codesign --verify --deep --strict "$extracted"
spctl --assess --type execute --verbose=4 "$extracted"
"$extracted/Contents/MacOS/studio-printer-link" --check-installation
~~~

Submit the exact signed package. An Xcode export that re-signs the runtime binaries changes the file hashes in the sealed manifest. Verify that the final ZIP contains the same signed files with only the stapled ticket added.

### Build 31 installation checks

Use two disposable native Mac profiles. Keep the owner’s installation untouched. In the first, open the extracted customer copy as a new user, finish setup with test devices and verify the app and both services after login. In the second, start with the public build 29 ZIP from `v1.1.3-companion.12474` and verify its published checksum. The expected SHA-256 is `9be5199046dd07a6957a9f672dcf7646d7ec06b87798451b60a098a046eb068e`.

Use synthetic printer and device records. Exercise the installed update, check that the original pairings, printer choices and permissions survive, then verify both services report the new build after restart. Exercise failure recovery in a disposable copy. The build 29 customer app uses `FreshRuntime` and `controller.fresh_update`. The separate supervised-server migration allowlist does not apply to this package. A fixture with simulated services covers data migration and rollback only. Record native installation and restart results separately.

### Updating a paired Mac

Use the numbered app to upgrade a paired Mac. The source link in the packaged notice points to this release even though the notice was prepared during beta testing.

1. Finish any print, transfer, camera session or pending setup. Quit the original Companion window. Leave the original app in place and its background services running.
2. Open the verified ZIP and move **Polyform Slicer Companion 31.app** into Applications as a separate copy. If Finder asks to replace anything, cancel. Open the numbered copy. A new installation without saved setup follows the usual pairing flow.
3. Check the installed and offered build numbers. If you expected an update and see fresh setup, quit and verify that you are signed in to the original Mac account. Do not pair again.
4. Select **Install Update** once. Leave the window open while Companion checks the installation again, keeps a copy of your old app and restarts its services. A stale review or active work stops the update. Resolve the message before checking again.
5. After success choose **Show Updated App**, quit the separate update copy and open the updated original. Check each saved printer and device pairing, away-from-home status and login preference. Restart and sign back in to confirm the same setup. Only the separate update copy can be put away after verification.

If startup fails and Companion confirms restoration, open the original to check that it works. If the outcome is unclear, keep both copies and any backups. Open the installed app to finish an interrupted transaction. If Finder already replaced a paired app outside the updater, restore the exact verified prior version at the recorded location from an intact backup or original public package. Keep your data in place. Do not edit the installation record, erase your pairings or change a signature to force startup.

For qualification, inspect the private backup directory beside the installed app, named `.polyform-companion-backup-*`. The previous app resides in `rollback/previous/`. Verify the previous signature and the saved file hashes. For an interrupted backup, the installed app resumes the committed journal. Preserve the work directory if recovery cannot finish. Use a disposable test account for failure injection.

### Automatic updates from build 31

Build 30 and earlier need the one-time numbered installer above. After installation, the title bar shows the running build, even when the app keeps an older filename. The **Updates…** button on the connections screen opens settings. **Check for Updates…** in the app menu checks immediately. A manual check can download a verified archive while automatic updates are off. It cannot install that archive. Enable automatic updates or use the separate official installer.

Automatic updates start enabled. The existing per-user LaunchAgent runs at 03:30 local time. Installation is limited to 03:00–05:00. Quit the window when finished. The services stay available in the background. A print, paused job, pending transfer, camera stream, pairing change or uncertain activity postpones the update. An unavailable feed leaves the installation alone.

The installed app runs `controller.mac_update`. It checks the signed Mac feed using the public verification key in `controller/update_trust.py`. Publish the short-lived signed manifest only after verifying the final stapled ZIP. Its checksum must cover those exact bytes. The owner-only `private/updates` directory holds the setting and cache. The expected ZIP has one root named `Polyform Slicer Companion <build>.app`. The updater checks the archive, team, Developer ID, bundle identity, runtime seals, increasing build number and Gatekeeper notarization before activation. It checks the copy again before stopping services. It keeps the original app path and the existing 03:30 registration. A failed service restart triggers restoration. Keep any recovery files until the app confirms a healthy installation.

Verify a second update with another signed build in a disposable profile. Check that the service heartbeat and controller identify the new build, that both mobile pairings remain usable, and that the restored app starts again after an induced health failure. Offline tests use synthetic records, a test signing key and simulated services. They do not qualify real Apple signatures, hardware, release availability or native installation.

### Operator checks

**Do not use Finder Replace on a paired installation.** The existing manifest pins the helper and its runtime. Replacing the app alone leaves stale pins and startup fails with `runtime_file_changed`. Keep the working app in place. The older staged-app folder is no longer an unattended update source.

The explicit update tool is for operators. Run it only within the disposable test account that owns the installation. It resolves the account home via `getpwuid`, so overriding `HOME` will not isolate a test. Never use sudo. Close Companion windows, keep the two existing services available and make sure there is no active print, transfer, camera stream or pending setup. Verify the customer ZIP checksum, ticket, Developer ID, team, Gatekeeper result and offline check above before executing anything from the candidate.

Keep the candidate at a separate, canonical absolute path. Set `CANDIDATE` to that extracted app and `PREVIOUS_OUT` to a new absolute path ending in `.app` under an existing writable backup directory. Use the candidate's bundled interpreter from its own source directory.

~~~sh
runtime="$CANDIDATE/Contents/Resources/FreshRuntime"
cd "$runtime/source" || exit 1
"$runtime/python/bin/python3.13" -E -s -B -m controller.fresh_update inspect --candidate "$CANDIDATE"
~~~

Compare the returned `previous_build` and `candidate_build` with the two verified packages' sealed `source/controller/companion-build.json` identities. The display labels alone can match. Check that `service_changes` is false and `printer_actions` is zero. Stop on any unexpected identity or error. Only after reviewing that exact plan, set `REVIEWED_PLAN` to the returned `plan_sha256` and apply it.

~~~sh
"$runtime/python/bin/python3.13" -E -s -B -m controller.fresh_update apply \
  --candidate "$CANDIDATE" --expected-plan "$REVIEWED_PLAN" --previous-out "$PREVIOUS_OUT"
~~~

Require `committed`, the expected build identities and an intact old app at the returned `previous_app` path. Check setup, pairings and service health again after login. On a changed plan stop and inspect again. On any recovery error preserve the app, journal and backup for diagnosis. Never edit the recorded pins or erase the user’s setup to force an upgrade. The operator command is a separate diagnostic. Qualify the customer window and numbered ZIP independently before publication.
