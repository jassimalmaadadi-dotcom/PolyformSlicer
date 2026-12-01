# Local authenticated printer reports for the Mac controller

This executable connects to the explicitly paired printer's local TLS/MQTT
service and sends original reports over a private inherited pipe. It does not
load the official networking plugin, read Bambu account files, extract another
app's credentials, change Cloud/LAN mode, or send actuation commands. It has no
HTTP listener, install/startup action, or automatic reconnect. **It has not been
run against a live printer.**

Checkpoint 2026-10-16: **30 Swift tests passed** (0.035s total), and **4 packaged
CLI tests passed** (0.132s). The CLI tests checked original Swift uptime against
this Mac's exposed `CLOCK_UPTIME_RAW` (clock 8), not process-relative Python
monotonic time. Final executable SHA-256:
`93246360949362565c5092a7d33fc30b572516ba7426b1aa05c6735e6ea228ed`.
Source-manifest SHA-256:
`3e76225f96b4ea4b75ce5b12dbc6f2557994c54f0f0a8b399bddc2f5f7d8b2cb`.

## Build and isolated verification

From the native repository:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 controller/reports/generate_sources.py --check
swift test --package-path controller/reports --jobs 2 --force-resolved-versions
bash controller/reports/build.sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s controller/reports -p test_cli.py -q
```

`build.sh` builds and packages only. The resulting executable is
`controller/reports/build/StudioReportReader.app/Contents/MacOS/studio-report-reader`.
Run that bundled copy when connecting: its immutable vendor certificate resource
is required by the original trust implementation. Pin the executable SHA-256 in
the parent process before launching it. This is a development ad-hoc signature;
stable deployment signing and Keychain access approval are separate setup work.

The source manifest records byte-identical copies of the existing native MQTT
codec, vendor trust policy, X.509 policy, dependency lockfile, vendor anchors,
and synthetic test certificates. `generate_sources.py --refresh` is an explicit
source-update action; ordinary builds require `--check` and fail on drift.
Original production Swift files are not changed. Dependencies retain the same
exact versions and revisions as `verification/lan/Package.resolved`.

The isolated suite covers fake TCP fragmentation, accepted/wrong/rejected
CONNACK/SUBACK, TLS rejection before any MQTT credential bytes, original receipt
clocks, wrong topics, retained/DUP/early reports, oversized payloads, query
allowlisting, deadlines, keepalive, epoch termination, private-pipe permissions
and bounds, and offline synthetic TLS certificate validation. Tests never
construct a live Network.framework connection. A disabled runtime test verifies
that neither credential access nor networking is needed to return `disabled`.

## Exact parent interface

```text
studio-report-reader --config-fd N --report-fd M [--credential-fd K]
```

Only inherited anonymous pipes owned by the same uid are accepted, descriptor
numbers must be distinct and greater than 2, and their access direction is
checked. Config and credential pipes must reach EOF within three seconds.
Stdout, stderr, files, named FIFOs, sockets, and TCP listeners are not report
destinations. Never pass a secret in command arguments or environment values.

Config is UTF-8 JSON, maximum 4096 bytes, exact keys:

```json
{
  "schema_version": 1,
  "enabled": false,
  "host": "192.168.1.2",
  "serial": "TESTH2C123456789",
  "credential_source": "keychain",
  "request_initial_status": false
}
```

Optional `status_refresh_seconds` is an integer from 10 through 300 and requires
both `enabled:true` and `request_initial_status:true`. Omission preserves the
initial-only behavior. The parent must explicitly qualify an appropriate
interval for its exact printer; this does not replace the native conservative
300-second policy for P1 devices. The current H2C integration uses an explicitly
configured 10-second interval and retains original incoming report receipts.

Values above are synthetic. `enabled:false` prevents credential reads and
network creation. Host must be a private/link-local IP literal; no DNS, public
address, loopback, IPv4-mapped IPv6 or scope-ID bypass is accepted. Serial is
validated by the unchanged native policy.

For `credential_source:keychain`, the helper reads only its own service
`org.polyform.Studio.controller-reports`, account `lowercase SHA256(serial)`.
The lookup suppresses interactive authentication prompts: locked or unavailable
items fail closed. The owner must provision that dedicated item once and allow
the signed helper to access it; this package does not silently transfer an iPad
Keychain item or read Bambu Studio's saved code. No daily re-entry is required
after legitimate Keychain enrollment. This task did not enroll any credential.

For `credential_source:pipe`, `--credential-fd` is required. That pipe contains
only the owner-provided access code, raw UTF-8, 1–128 bytes, no newline/control
characters, then EOF. It is ephemeral and is not saved. The other mode rejects a
credential pipe. This supports an already authorized private launcher without
embedding the secret in configuration, argv, logs or diagnostic files.

## Private binary report framing

Each frame is:

```text
uint32 big-endian bodyLength
uint32 big-endian metadataLength
metadataLength UTF-8 JSON bytes
remaining body bytes = original raw MQTT JSON payload
```

`bodyLength <= 4 + 4096 + 262144`; metadata is at most 4096 bytes and a report
payload is at most 256 KiB. It is rejected, never truncated. Writes have a
two-second deadline; output failure stops the subscriber. No payload is written
to disk or stdout. The parent must bound its reads and retire consumers on EOF,
truncated framing, wrong binding, invalid metadata or process failure.

Required metadata fields (exact names):

```json
{
  "schema_version": 1,
  "kind": "report",
  "session_id": "00000000-0000-4000-8000-000000000001",
  "serial_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "sequence": 1,
  "received_at": 1800000000.125,
  "received_monotonic": 50.25
}
```

`received_at` is epoch seconds; `received_monotonic` is
`ProcessInfo.processInfo.systemUptime`, captured at the original network receive
callback before codec/session buffering or IPC output. The parent must use a
compatible uptime clock (or an explicitly validated clock mapping), not replace
these times with the time it reads the pipe. Multiple complete packets in one
callback legitimately share receipt times and have increasing sequences.
On this Mac, Python 3.9 `time.monotonic()` is process-relative; do not directly
compare it with Swift uptime. The parent uses `CLOCK_UPTIME_RAW` to derive the
original report's age and maps that age into its own monotonic domain, checking
wall/host-age coherence. The packaged offline CLI test checks the helper's raw
uptime against `CLOCK_UPTIME_RAW` where the Python constant is exposed.

`subscribed` is the first accepted event, sequence 0 and empty payload. It means
the configured serial passed the unchanged TLS policy, MQTT authentication
succeeded, and the exact `device/<serial>/report` subscription was acknowledged.
Each admitted report has increasing sequence >=1. `disconnected`/`error` after
subscription has the next sequence; pre-subscription errors use 0. Non-report
events have empty payload. Error adds exactly one field, `code`. A new process
has a new UUID; old reports never carry into a new epoch.
Connection, authentication and subscription deadlines are respectively 25, 15
and 15 seconds. Allow the staged startup budget in the parent; an established
session's keepalive-response deadline is 10 seconds. There is no endless wait.

Fixed error codes: `disabled`, `invalid_configuration`, `credential_unavailable`,
`invalid_credential`, `trust_unavailable`, `tls_rejected`, `network_unavailable`,
`authentication_rejected`, `subscription_rejected`, `protocol_rejected`,
`connection_timeout`, `authentication_timeout`, `subscription_timeout`,
`keepalive_timeout`, `output_unavailable`, `cancelled`. Before config validation,
an error's unknown serial hash is 64 zeroes; no subscription is possible.
If even the report pipe cannot be opened, the process exits without a frame.

## Transport and evidence policy

- Same pinned vendor CA resource and exact serial/SNI validation as native:
  `StudioPrinterTrust.swift` and `StudioPrinterCertificatePolicy.swift`, no
  TOFU, system-root substitution, accept-all block or TLS-failure fallback.
  This is vendor-anchor pinning plus exact certificate serial identity, not a
  newly invented per-device leaf pin.
- MQTT 3.1.1 clean session, random 23-byte client ID, username `bblp`, the owned
  LAN access code as password. Credentials are sent only after TLS `.ready`.
- Only exact report-topic QoS 0/1 publications are accepted. QoS 1 reports are
  acknowledged. Retained reports, DUP redeliveries, and reports buffered before
  SUBACK are discarded as freshness evidence; none receive a new arrival time.
- Default run sends only CONNECT, SUBSCRIBE, PUBACK and PINGREQ. Explicit
  `request_initial_status:true` adds the two unchanged native fixed QoS-0,
  non-retained `pushall` and `get_version` requests once after subscription.
  Explicit `status_refresh_seconds` additionally sends only that fixed `pushall`
  query at the configured interval while subscribed; no catch-up burst occurs
  after a delayed timer, and no query is sent after retirement. Version is still
  requested only once. There is no arbitrary publish API. Without a separately
  qualified interval, the parent must preserve the native 300-second conservative
  request throttle across restarts; this helper has no reconnect loop.
- No baseline/merged snapshot is emitted. The parent routes original bytes to
  trusted per-field providers, preserving their received timestamps. A newer
  unrelated report cannot make an old home flag, slot identity, drying setting
  or task ID fresh. A usable full snapshot, module inventory and field cadence
  must be checked separately before making control capabilities available.

## Why this path, and remaining integration

`verification/lan/Package.swift` and `Probe.swift` already establish a macOS
compilation path for the same native protocol/policy. The sanitized historical
`results/lan-macos-live-20261012-02.json` records accepted subscription and actual
H2C full status at 1061 ms. It is evidence for the old source revision, **not a
live acceptance of this new helper or today's Cloud-active behavior**. The new
target avoids the current native LAN class's later remote-UI dependencies.

The public source `NetworkAgent.hpp:25–42,156–173` exposes callback/subscribe
wrappers, but `NetworkAgent.cpp:262–308,604` resolves a proprietary plugin inside
the caller's own agent. It does not expose an authenticated public IPC feed from
the already-running official app. Reusing that app's private login files or
memory is unnecessary and outside this design. A separately supported cloud
SDK/login integration remains a distinct option, not a prerequisite here.

Bambu's [authorization announcement](https://blog.bambulab.com/firmware-update-introducing-new-authorization-control-system-2/)
explicitly preserves status monitoring while restricting control operations.
That policy does not prove individual H2C report fields/cadence or on-demand
queries in every firmware mode. The helper never switches modes; the root
operator must verify actual status while Cloud remains connected.

To feed the domains: preserve raw `print.home_flag` (unsigned 32 bits; normalize
low three bits only inside the motion provider), `gcode_state`,
`upgrade_state`, actual task identifiers, and the original AMS arrays/settings.
For AMS physical serials, consume the received `info.command:get_version`
module `sn`, not a displayed product name. Upstream
`DeviceManager::get_ams_version` at 919–937 maps `ams/ID`, `ams_f1/ID`, `n3f/ID`
and `n3s/ID`; native `StudioPrinterFirmwareModule` intentionally omits serials,
so the controller must parse original version replies separately and retain
their provenance. No report proves a missing physical spool UID.

Parent-owned remaining work: pin/launch the helper and bind its private pipe;
create/retire provider instances per verified session; legitimate one-time Mac
credential enrollment; qualify actual Cloud-preserving read-only reports and
their cadence; then connect existing guarded official-UI adapters. None of
those remaining steps are represented as completed by these software tests.
