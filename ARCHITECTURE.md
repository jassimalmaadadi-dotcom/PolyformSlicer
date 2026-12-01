# Architecture

The iPad owns the editable project, undo history and slicing engine. The phone owns a device interface. Desktop Companions manage their own pairing and printer state. The relay connects paired endpoints across networks.

| Source | Responsibility |
| --- | --- |
| `Studio/Sources` | SwiftUI views, file library, recovery, rendering, print review, phone device controls and routing |
| `bridge` and `core` | Apple/native boundary, Bambu engine adapter, document lifecycle, profile composition and verified print packages |
| `core/native-build` and `scripts/native-build.py` | Pinned upstream sources, dependency recipes and platform-specific builds |
| `Packages/PrinterFileTransfer` | TLS trust, file transfer, immutable package handling and pairing primitives |
| `controller/server` | Authenticated Companion API, bounded uploads, durable operation records and storage |
| `controller/printer-link` | Mac window, enrollment, signed runtime checks and platform integration |
| `controller/windows` | Windows UI, DPAPI storage, FTPS transport, portable distribution and per-user setup |
| `controller/cloudflare` | Relay enrollment, session routing and bounded forwarding |

## A project edit

The UI submits an edit to the native document session. A revision identifies the result used for display, undo and slicing. Staged opens have a separate commit step. If its acknowledgment is lost, the app checks which document the engine committed before another edit or save. While reslicing, the previous picture can remain visible. Stale slice results cannot authorize Print. Editable exports retain geometry and settings. Sliced packages carry toolpaths and plate metadata.

## A printer connection

Local discovery and a one-code setup connect the mobile client and the Companion. Pairing establishes proof and trust material. Discovery labels alone confer no authority. The mobile client selects a current printer session and rechecks material and nozzle assignments. The Companion and printer enforce the applicable authorization and model restrictions. The non-local path uses a configured relay and allows only qualified destinations and services.

## Extending the project

Keep geometry changes in the engine adapter. Keep protocol validation shared across platforms and put OS key storage, process management, and UI in the respective frontends. Cover cancellation, ambiguous acknowledgments, restarts, and stale reports when changing a stateful operation. Exercise safety-sensitive behavior with synthetic endpoints.
