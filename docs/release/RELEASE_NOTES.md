# Polyform Slicer release notes

## Polyform Slicer 1.1.3 (124.74)

Release tag `v1.1.3-beta.12474` · [iPad and iPhone source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-beta.12474/Polyform-Slicer-iOS-1.1.3-124.74-source.tar.gz) · [Companion downloads, corresponding sources and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.3-companion.12474)

The App Store manages mobile availability separately.

- On iPad, import from Files, identify the selected printer, flip a model and reach Save for USB from Preview. Offline X2D setup and the archived preview are available without pairing.
- Choose Same network to use the printer directly. For Away from home, set up a computer with Companion on the printer’s network. Printer availability and mobile connections are shown separately.
- Check job status, filament and controls on iPhone in portrait. Zoom into the camera picture or review a rejected connection from the printer screen.
- Print review checks the chosen feed and nozzle. Upload alone cannot confirm a print. If the app is waiting for a status report, check the printer before sending again.
- In builds offering usage sharing, the app asks before sending any counts. Share Analytics stays on through updates. Not Now defers until the next update. An explicit switch-off in Settings persists.

For the Mac 29 upgrade, quit the original window and keep that app in place. Open the separate numbered app from Applications, review both builds and choose **Install Update**. If Finder asks to replace an app, cancel. [Mac update and recovery](../../SUPPORT.md)

Windows 124.74 is an unsigned beta. Native Windows 11 installation and upgrade remain unverified.

For print jobs requiring the new review, install a compatible Companion on the computer first. An older host can still be paired. Direct LAN and saving a USB-ready file remain independent.

## Companion for 1.1.2 (124.73)

[124.73 downloads, source and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.2-companion.12473) · [Matching iPhone/iPad source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.2-beta.12473)

The desktop packages for this release were Mac build 28 (signed and notarized) and Windows build 124.73 (unsigned Setup or portable ZIP). Clean installation and in-place upgrade checks passed with synthetic settings and pairings. Printer compatibility changes were verified in software; physical printing has not been verified.

## Companion for 1.1.1 (124.71)

[Release and corresponding source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.1-beta.12471) · [SHA-256 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/SHA256SUMS.txt) · [iPhone/iPad source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-iOS-1.1.1-124.71-source.tar.gz)

- **Mac:** [Build 27](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-macOS-arm64-build27.zip) for Apple silicon with macOS 14 or later. The download is signed and notarized.
- **Windows:** [124.71 x64 Setup](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-x64-Setup.exe) and [portable ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-x64.zip). Windows may show **Unknown publisher**. Use the [same-account upgrade instructions](../../controller/windows/INSTALLER.md). Windows 11 ARM64 can use the portable x64 app under emulation, not the x64 installer.
- The Companion pairing screen now explains where to enter its six-digit code on iPad or iPhone. Support for an older A1 mini certificate profile keeps printer identity and certificate verification in place.

The exact Windows Setup passed clean install, launch, uninstall and an in-place upgrade from public build 124.70 on a Windows Server 2025 x64 VM. The upgrade preserved synthetic paired-device records and the sign-in preference. The portable package launched under emulation on a Windows 11 ARM64 VM. These tests did not exercise physical printers. Mac Gatekeeper and notarization checks passed. [Known limitations](KNOWN_LIMITATIONS.md)

On iPhone, 1.1.1 keeps the camera in portrait and adds full-screen pinch-to-zoom. It also adds clearer printer status and supported alerts. On iPad and iPhone, the app adds Companion download and feedback links. The Apple build is separate from the desktop downloads.

[Previous 124.70 release](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.0-beta.12470) · [Build from source](BUILD.md)

If you report an issue, include the app and Companion builds, printer model, firmware and the step where it went wrong. Keep access codes and personal project files private.

[Original public source beta (v0.1.0-beta)](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v0.1.0-beta).

## Apple build 124.73 historical changes

- The iPad adds full 360° model orbit in Prepare and Preview, with a dedicated Underside view.
- Direct print review supports the expanded Bambu printer catalog. Verify the matching printer profile and filament before starting.
- Sync AMS reviews loaded spools, including AMS Lite inventory, and lets you apply them to Prepare.
- X2D USB export supports offline AMS setup and embeds the plate preview. Choose the physical AMS slot on the printer.
- Save a sliced file on the iPad or send it to printer storage separately from starting a print.
- Usage measurement is optional, starts off and stores its data on the device.

The new firmware-only A1 identity and H3C/P3C rack support through Companion require updated desktop software. The downloads above are the existing Companion versions.

## Connect a printer

- Open **Settings** on iPad or **Tools** on iPhone. Under **Printers**, tap **Connection** or the saved printer’s name.
- For a printer that already works locally, tap **Set up non-local access**. In **Pair a computer**, choose your Mac or Windows PC and enter the six-digit code shown by Companion. Start with the printer, computer and mobile device on the same local network.
- Keep the paired computer awake, online and running Companion when you use a different network. Expand **Connection details** on the computer to see the paired devices and their saved printers.

The iPad settings include 30 infill pattern thumbnails and 39 help diagrams with light and dark appearances. [Connection guide](../../README.md#connect-a-printer) · [Build instructions](BUILD.md) · [Platform limitations](KNOWN_LIMITATIONS.md) · [Support](../../SUPPORT.md)
