<a name="polyformslicer"></a>

# Polyform Slicer

Prepare, slice, and preview 3D prints on **iPad**. Use **iPhone** to follow a print, see the live camera, and adjust supported printer controls. Both interfaces ship in one Apple app. A compatible Bambu Lab printer is optional for slicing and required for live monitoring and control.

<a name="download-companion"></a>
<a name="download-polyformslicer-companion"></a>

## Download Polyform Slicer Companion

The current Companion downloads are Mac build 27 and Windows build 124.71.

| Computer | Download and install |
| --- | --- |
| Apple silicon Mac with macOS 14 or later | [Download Mac Companion build 27](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-macOS-arm64-build27.zip). Unzip it, move **Polyform Slicer Companion** to **Applications**, then open it. Apple notarized this build. |
| Windows 11 x64 PC | [Download Windows Companion Setup](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-x64-Setup.exe). Open Setup, then open **Polyform Slicer Companion** from the Start menu. This beta installer is unsigned. Windows may display **Unknown publisher**. [Portable ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-x64.zip). |

The release includes a Windows portable ZIP, the matching Mac and Windows source archives, and SHA-256 checksums. [Release notes and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.1-beta.12471) · [Windows installation help](controller/windows/INSTALLER.md)

## Try your first slice

1. On iPad, open an editable workspace and choose **Open sample project** from the Project menu. You can also import your own editable 3MF.
2. In **Prepare**, select the printer profile, arrange your parts and set the filament and print settings.
3. Tap **Slice plate** and open **Preview**. Step through layers to inspect the toolpaths, estimated time and material use.
4. Open **Print** and review the printer, sliced plate and filament feed. Map the AMS slots or, for a single-filament print on a supported single-nozzle printer, choose **Use external spool** and confirm what's loaded. Tap **Print** to start. Use **Save sliced file** for a local export or **Send file only** when printer storage is available.

The source build includes Prepare presets for A1 mini, A1, A2L, P1P, P1S, P2S, P3C, X1, X1 Carbon, X1E, X2D, H2S, H2D, H2D Pro, H2C and H3C. Printing and controls depend on the printer, firmware and connection.

For H3C and P3C network printing, connect directly on the same network and use one nozzle diameter with matching AMS feeds. On the P3C, feed the filament into the assigned hotend on the printer, then refresh the Print sheet. Use **Save sliced file** for mixed nozzle sizes or when the printer can't be reached directly.

## Connect a printer

On **iPad**, open **Settings**. On **iPhone**, open **Tools**. Under **Printers**, tap **Connection** or **Set up your printer**. Allow Local Network access when prompted.

### Local connection

Use this when your phone or tablet and printer are on the same network.

1. On the printer, open its LAN settings. Enable LAN Only Mode and Developer Mode where the printer and firmware require them. The printer shows its **eight-character LAN access code** here.
2. In Polyform Slicer, choose **Local connection**, select the discovered printer and enter that access code.
3. Open **Device** on iPad or **Printer** on iPhone to see status. Turn on the camera to check the live view. A local connection works without a desktop Companion.

### Non-local connection with Companion

Use this to reach the printer when the phone or tablet moves to another network. Start pairing while the printer, computer and mobile device can reach each other on the printer’s network.

1. Open **Polyform Slicer Companion** on the Mac or Windows PC that will stay with the printer. Choose **Pair iPad**, **Pair iPhone**, or **Pair another device**. Companion displays a six-digit code.
2. Return to **Settings** on iPad or **Tools** on iPhone. Under **Printers**, open **Connection** or tap your saved printer’s name. Choose **Set up non-local access** for a printer that already works locally. For first setup, choose **Non-local connection** and follow the printer setup prompts.
3. In **Pair a computer**, choose your Mac or PC and enter the six-digit Companion code. Wait for **Computer paired**. You can add non-local access to an existing local connection without resetting the printer setup.
4. Leave the computer awake, online and running Companion. On Mac, **Finish setup** closes the setup window and keeps the connection running. Reopen Companion and expand **Connection details** to see the saved printers, their status and which printer each device selected. Each device keeps its own printer list. Removing a shared printer from one device preserves it for the other.

| Prompt | Where to look | What it connects |
| --- | --- | --- |
| Printer access code · 8 characters | Printer screen, under LAN settings | The app or Companion to the printer |
| Pairing code · 6 digits | Polyform Slicer Companion on the computer | The phone or iPad to that computer |

For a printer that does not appear in discovery, use the manual option in **Connection** and follow the app’s prompts. To pair from scratch, use **Reset connection** in the same settings. [Setup help and troubleshooting](SUPPORT.md)

## Platforms

| Component | Platform | Role |
| --- | --- | --- |
| iPad app | iPadOS 26 or later, landscape | Project library, Prepare, Preview, Print review and Device |
| iPhone app | iOS 26 or later | Printer status, camera, files, temperatures, fans, materials and supported printer controls |
| Mac Companion | Apple silicon Mac, macOS 14 or later | Pairing, local printer communication and non-local access |
| Windows Companion | Windows 11 x64 | Per-user desktop Companion with pairing, printer communication and non-local access |
| Relay | Cloudflare Workers and Durable Objects | Connects a paired phone or tablet to its Companion across networks |

The iPhone and iPad share an Apple app target. The independent source release number appears alongside platform-specific versions used for upgrades.

Printer commands can move or heat hardware. The app checks model, connection, and compatibility and requires the relevant confirmation. An uncertain print submission must be reconciled against the printer before another submission. [Architecture](ARCHITECTURE.md) · [Security and privacy](SECURITY.md)

## Install and contribute

[Download the matching Apple 1.1.1 (124.71) source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-iOS-1.1.1-124.71-source.tar.gz). The archive includes the source receipt, native dependency recipes, patches, and licenses. [Build instructions](docs/release/BUILD.md) · [Windows setup](controller/windows/README.md) · [Known limitations](docs/release/KNOWN_LIMITATIONS.md) · [Contributing](CONTRIBUTING.md)

Polyform-authored source is licensed under GNU AGPL version 3 only. Retained third-party materials have their own terms. Project and vendor marks remain reserved. The native slicer incorporates Bambu Studio, which descends from PrusaSlicer and Slic3r. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Release notes](docs/release/RELEASE_NOTES.md)
