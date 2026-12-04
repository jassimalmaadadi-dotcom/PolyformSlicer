# Polyform Slicer

Polyform Slicer is a landscape iPad slicer and a companion iPhone app for Bambu printers. On iPad you can open an editable 3MF, arrange and modify the parts, adjust process and filament settings, slice on the device, and inspect the resulting toolpaths. On iPhone you can monitor and control a supported printer. The phone opens the printer interface directly.

**v0.1 Beta** is the first public source release. Source build instructions, platform checks and outstanding distribution requirements are recorded below. No public installer, App Store listing or TestFlight invitation is supplied by this repository. [Build instructions](docs/release/BUILD.md) · [Known limitations](docs/release/KNOWN_LIMITATIONS.md)

## Platforms

| Component | Platform | Role |
| --- | --- | --- |
| iPad app | iPadOS 26 or later, landscape | Project library, Prepare, Preview, Print review and Device |
| iPhone app | iOS 26 or later | Printer status, camera, files, temperatures, fans, materials and supported printer controls |
| Mac Companion | Apple silicon Mac, macOS 14 or later, with the required signing identity | Pairing, local printer communication and non-local access |
| Windows Companion | Windows 11 x64 | Per-user desktop Companion with pairing, printer communication and non-local access |
| Relay | Cloudflare Workers and Durable Objects | Connects a paired phone or tablet to its Companion across networks |

The iPhone and iPad share an Apple app target. [Support](SUPPORT.md) · [Privacy policy](PRIVACY.md) The independent source release number appears alongside platform-specific versions used for upgrades.

## Get started

1. On iPad, open **Projects**, import an editable model or 3MF project, and select the intended printer profile. A connected printer with a different model can be offered as a one-tap profile change.
2. In **Prepare**, review the plate, materials and settings. Slice and open **Preview** to check layers, print time, and material use. Open **Print** to review spool and nozzle assignments before sending a job.
3. For local printer access, enable the printer’s supported LAN Only and Developer Mode settings. Choose **Local connection** in the mobile app and follow its setup steps. Hardware and firmware determine which controls appear.
4. For non-local access, run the Companion on a computer on the printer’s network. Choose **Pair a device** on the computer and **Pair a computer** on the phone or iPad. Enter the temporary code there. The release operator supplies the relay configuration when building the Companion. Customers do not need Cloudflare accounts.
5. For an independent file copy on iPad, choose **Save on this iPad**. Files places the copy in the app’s **Exports** folder under **On My iPad**. A repeated name creates a separate file. The original project and its undo history stay available.

Printer commands can move or heat hardware. The app checks model, connection, and compatibility and requires the relevant confirmation. An uncertain print submission must be reconciled against the printer before another submission. [Architecture](ARCHITECTURE.md) · [Security and privacy](SECURITY.md)

## Install and contribute

Build the Apple app from source using the Apple toolchain and pinned engine inputs. A Mac Companion for other users needs valid signing and notarization. On Windows, use an approved release’s per-user installer or extract its entire portable ZIP. An operator building from source supplies the deployment host. [Apple and desktop builds](docs/release/BUILD.md) · [Windows instructions](controller/windows/README.md) · [Contributing](CONTRIBUTING.md)

Polyform-authored source is licensed under GNU AGPL version 3 only. Retained third-party materials have their own terms. Project and vendor marks remain reserved. The native slicer incorporates Bambu Studio, which descends from PrusaSlicer and Slic3r. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Release notes](docs/release/RELEASE_NOTES.md)
