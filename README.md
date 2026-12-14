<a name="polyformslicer"></a>

# Polyform Slicer

Polyform Slicer is a landscape iPad slicer and a companion iPhone app for Bambu printers. On iPad you can open an editable 3MF, arrange and modify the parts, adjust process and filament settings, slice on the device, and inspect the resulting toolpaths. On iPhone you can monitor and control a supported printer. The phone opens the printer interface directly.

<a name="download-polyformslicer-companion"></a>

## Download Polyform Slicer Companion

For access away from home, install **Mac 31** or **Windows Setup 124.76** if you have an older Companion. Keep your existing pairing. These builds support automatic updates while idle. Portable Windows copies need manual updates. Direct LAN and offline iPad export still work without Companion. The mobile app is distributed separately on the App Store.

- **Apple silicon Mac, macOS 14 or later.** [Download build 31](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/Polyform-Slicer-Companion-macOS-arm64-build31.zip). Unzip and move **Polyform Slicer Companion 31.app** to Applications as a separate app. Keep the original in place. Cancel if Finder asks to replace it. For an update, finish active jobs, quit the original window, open the numbered copy and choose **Install Update**. [Instructions and recovery](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.4-companion.12476).
- **Windows 11 x64.** [Download Setup 124.76](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/Polyform-Slicer-Companion-Windows-x64-Setup.exe) or the [portable ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/Polyform-Slicer-Companion-Windows-x64.zip). This beta is unsigned and has not been run on Windows 11. Windows may show **Unknown publisher**. Upgrade under the same Windows account without uninstalling first. See the [Windows setup and upgrade guide](controller/windows/INSTALLER.md).
- **Windows 11 ARM64.** Setup requires x64. The portable x64 ZIP requires emulation on ARM. Build 124.76 has not been verified on ARM.

[Mac and Windows release notes](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.4-companion.12476) · [Mac checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/SHA256SUMS-macOS.txt) · [Windows checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/SHA256SUMS.txt) · [Previous desktop builds](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.3-companion.12474) · [1.1.4 mobile source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.4-beta.12479) · [1.1.3 mobile source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.3-beta.12474) · [1.1.2 mobile source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.2-beta.12473)

<details>
<summary>Previous downloads for 124.69</summary>

[Mac build 25](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12469/PolyformSlicer-Companion-macOS-arm64-build25.zip) · [Windows installer](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12469/PolyformSlicer-Companion-Windows-x64-Setup.exe) · [Portable Windows ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12469/PolyformSlicer-Companion-Windows-x64.zip)

</details>

## Platforms

| Component | Platform | Role |
| --- | --- | --- |
| iPad app | iPadOS 26 or later, landscape | Project library, Prepare, Preview, Print review and Device |
| iPhone app | iOS 26 or later | Printer status, camera, files, temperatures, fans, materials and supported printer controls |
| Polyform Slicer Companion for Mac | Apple silicon Mac, macOS 14 or later | Pairing, local printer communication and non-local access |
| Polyform Slicer Companion for Windows | Windows 11 x64 | Per-user desktop Companion with pairing, printer communication and non-local access |
| Relay | Cloudflare Workers and Durable Objects | Connects a paired phone or tablet to its Companion across networks |

The iPhone and iPad share an Apple app target. The independent source release number appears alongside platform-specific versions used for upgrades.

## Get started

1. On iPad, open **Projects**, import an editable model or 3MF project, and select the intended printer profile. A connected printer with a different model can be offered as a one-tap profile change.
2. In **Prepare**, review the plate, materials and settings. Slice and open **Preview** to check layers, print time, and material use. Open **Print** to review spool and nozzle assignments before sending a job.
3. For local printer access, enable the printer’s supported LAN Only and Developer Mode settings. Choose **Local connection** in the mobile app and follow its setup steps. Hardware and firmware determine which controls appear.
4. For non-local access, open Companion on a computer on the printer’s network. Put your iPad or iPhone on the same network for setup. Choose **Pair iPad**, **Pair iPhone**, or **Pair another device** on the computer. Open **Settings** on iPad or **Tools** on iPhone. Under **Printers**, tap **Connection** or the saved printer’s name. If you already connect locally, choose **Set up non-local access**. For a new setup, choose **Non-local connection**. Enter the six-digit code from Companion. Keep Companion running when connecting away from home.
5. For an independent file copy on iPad, choose **Save on this iPad**. Files places the copy in the app’s **Exports** folder under **On My iPad**. A repeated name creates a separate file. The original project and its undo history stay available.

Printer commands can move or heat hardware. The app checks model, connection, and compatibility and requires the relevant confirmation. An uncertain print submission must be reconciled against the printer before another submission. [Architecture](ARCHITECTURE.md) · [Security and privacy](SECURITY.md)

## Install and contribute

Build the Apple app from source using the Apple toolchain and pinned engine inputs. A Mac Companion for other users needs valid signing and notarization. On Windows, use an approved release’s per-user installer or extract its entire portable ZIP. An operator building from source supplies the deployment host. [Apple and desktop builds](docs/release/BUILD.md) · [Windows instructions](controller/windows/README.md) · [Contributing](CONTRIBUTING.md)

Polyform-authored source is licensed under GNU AGPL version 3 only. Retained third-party materials have their own terms. Project and vendor marks remain reserved. The native slicer incorporates Bambu Studio, which descends from PrusaSlicer and Slic3r. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Release notes](docs/release/RELEASE_NOTES.md)
