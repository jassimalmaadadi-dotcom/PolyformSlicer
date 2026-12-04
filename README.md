# PolyformSlicer

Prepare, slice, and preview 3D prints on **iPad**. Use **iPhone** to follow a print, see the live camera, and adjust supported printer controls. Both interfaces ship in one Apple app. A compatible Bambu Lab printer is optional for slicing and required for live monitoring and control.

## Download Companion

| Computer | Download and install |
| --- | --- |
| Apple silicon Mac with macOS 14 or later | [Download Mac Companion build 24](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12468/PolyformSlicer-Companion-macOS-arm64-build24.zip). Unzip it, move **PolyformSlicer Companion** to **Applications**, then open it. Apple notarized this build. |
| Windows 11 x64 PC | [Download Windows Companion Setup](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12468/PolyformSlicer-Companion-Windows-x64-Setup.exe). Open Setup, then open **PolyformSlicer Companion** from the Start menu. This beta installer is unsigned. Windows may display **Unknown publisher**. |

You can verify either download against the published SHA-256 checksum. [Release notes and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.0-beta.12468) · [Windows installation help](controller/windows/INSTALLER.md)

## Try your first slice

1. On iPad, open an editable workspace and choose **Open sample project** from the Project menu. You can also import your own editable 3MF.
2. In **Prepare**, select the printer profile, arrange your parts and set the filament and print settings.
3. Tap **Slice plate** and open **Preview**. Step through layers to inspect the toolpaths, estimated time and material use.
4. To print, open **Print** and review the selected plate, spool assignments and nozzles before sending it to the printer.

## Connect a printer

On **iPad**, open **Settings → Connection**. On **iPhone**, open **Printer** and tap **Set up** or **Connection**. Allow Local Network access when prompted.

### Local connection

Use this when your phone or tablet and printer are on the same network.

1. On the printer, open its LAN settings. Enable LAN Only Mode and Developer Mode where the printer and firmware require them. The printer shows its **eight-character LAN access code** here.
2. In PolyformSlicer, choose **Local connection**, select the discovered printer and enter that access code.
3. Open **Device** on iPad or **Printer** on iPhone to see status. Turn on the camera to check the live view. A local connection works without a desktop Companion.

### Non-local connection with Companion

Use this to reach the printer when the phone or tablet moves to another network. Start pairing while the printer, computer and mobile device can reach each other on the printer’s network.

1. Open **PolyformSlicer Companion** on the Mac or Windows PC that will stay with the printer. Choose **Pair iPad** or **Pair iPhone** beside the device you want to connect. Companion displays a six-digit code.
2. In the mobile app’s connection settings, choose **Pair a computer** when offered. If this is the first time the printer is being set up, follow the printer step using its LAN access code. When a configured Companion is available, the iPad can use its existing printer setup.
3. Select the computer and enter the **six digits shown by Companion**. Wait for **Connected**, then open the printer dashboard.
4. Leave the computer awake, online and running Companion. On Mac, **Finish setup** closes the setup window and keeps the connection running. Reopen Companion and expand **Connection details** to see each saved printer, its status and which printer each device selected. Use mobile build 124.68 or later for selection reporting. Each device keeps its own printer list. If both save a printer, removing it from one device preserves it for the other.

| Prompt | Where to look | What it connects |
| --- | --- | --- |
| Printer access code · 8 characters | Printer screen, under LAN settings | The app or Companion to the printer |
| Pairing code · 6 digits | PolyformSlicer Companion on the computer | The phone or iPad to that computer |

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

The release includes the source archive, Mac download, Windows installer and SHA-256 checksums. To build from source, follow the pinned dependency and native-engine instructions. [Build instructions](docs/release/BUILD.md) · [Windows setup](controller/windows/README.md) · [Known limitations](docs/release/KNOWN_LIMITATIONS.md) · [Contributing](CONTRIBUTING.md)

Polyform-authored source is licensed under GNU AGPL version 3 only. Retained third-party materials have their own terms. Project and vendor marks remain reserved. The native slicer incorporates Bambu Studio, which descends from PrusaSlicer and Slic3r. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Release notes](docs/release/RELEASE_NOTES.md)
