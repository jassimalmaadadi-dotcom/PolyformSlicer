# Polyform Slicer release notes

## Polyform Slicer 1.1.5 (124.81)

- Choose the source filaments for a mixed color and see the selected colors in the picker. Preview can also color toolpaths by object.
- On P1S and P2S, filament rows follow AMS tray order as you change the number of spools. Notes stay with a tracked spool when you move it.
- Print alerts distinguish cancellations from failures. If you share usage data, Slicer can correct a count when the printer confirms a start later. Job IDs stay private.
- Recover the solid parts of supported 3MF projects with **Import geometry only** when settings cannot be read. Slicing fixes cover supports, first-layer nozzle temperatures and collision checks for multiple copies.

Release tag `v1.1.5-beta.12481` · [Matching source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.5-beta.12481/Polyform-Slicer-iOS-1.1.5-124.81-source.tar.gz) · [Companion downloads](https://polyform.qa/slicer#companion)

## Polyform Slicer 1.1.5 (124.80) · Private TestFlight beta

- On P1S and P2S, filament rows follow AMS tray order when the number of loaded spools changes. Notes on tracked spools stay with the spool when you move it to another slot.
- In Preview, choose **Object** to color toolpaths by object. Before sending a print, Slicer rechecks large flushing volumes against the final filament assignments.
- If Slicer cannot read a 3MF project's settings, you can try **Import geometry only** for supported files. This opens the solid parts in a new project using your current print settings and leaves the original file unchanged.
- Slicing fixes cover support generation, first-layer nozzle temperatures and collision checks for multiple copies of an object.

In **Settings → License and credits**, choose **Save or share source code** to access the source bundled with this beta. Release tag `v1.1.5-beta.12480` and the source URL `https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.5-beta.12480/Polyform-Slicer-iOS-1.1.5-124.80-source.tar.gz` are reserved. The source archive has not been published at that URL.

## Polyform Slicer 1.1.4 (124.79)

- Connect another printer on the local network and see what to do if setup is interrupted. Print review keeps verified AMS details through partial updates and lets you retry a missing report.
- In Prepare, use **Sync to** to restore the connected printer, nozzle and filaments after changing a printer preset. Slice again to use the new setup.
- Follow prints on iPhone or iPad. The camera view and paused print controls include fixes for supported printers. Slicer still checks the current job before stopping a print.
- A one-time message explains when to use Companion. Direct LAN and offline USB export work without it. For remote access, install Mac 31 or later or Windows 124.76 or later using Setup. With automatic updates enabled, Companion can update while idle.
- One optional sharing switch replaces the separate local usage setting. Local measurement alone never enables sharing.

Release tag `v1.1.4-beta.12479` · [Matching source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-beta.12479/Polyform-Slicer-iOS-1.1.4-124.79-source.tar.gz) · [Companion downloads](https://polyform.qa/slicer#companion)

## Polyform Slicer 1.1.4 (124.78) · Private TestFlight beta

- If you select a different printer preset, open the Printer panel in Prepare and tap **Sync to** followed by the connected printer’s name. Slicer reapplies the reported printer, nozzle and filament setup. Slice again before sending the updated project.
- The Companion reminder can now appear on an idle Prepare screen after you open a project on iPad. It waits while a print, import or setup is in progress.
- If you use Companion, look for Mac 31 or later or Windows 124.76 or later using Setup. With automatic updates enabled, Companion updates itself while idle. Your existing pairing stays in place.

Release tag `v1.1.4-beta.12478` is reserved for the matching source at `https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-beta.12478/Polyform-Slicer-iOS-1.1.4-124.78-source.tar.gz`. Use **License and credits** to save or share the source bundled with this beta. The public release is unchanged.

## Polyform Slicer 1.1.4 (124.77) · Private TestFlight beta

- If you already use Companion, Slicer now gives you one reminder to update to Mac 31 or later or Windows 124.76 or later using Setup. Once installed, Companion updates while idle when automatic updates are enabled. You can keep your existing pairing.
- On iPad and iPhone you can now stop a paused H2C job when the printer reports a valid task number and a zero job number. Stop still asks for confirmation. You do not need to resume first.
- If Slicer cannot identify a print, you can request a fresh status check. Checking never sends Stop. Switching printers or jobs cancels an outstanding confirmation.
- The app checks the printer’s reply and the result for the same task before showing a confirmed stop.

Release tag `v1.1.4-beta.12477` is reserved for the matching source at `https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-beta.12477/Polyform-Slicer-iOS-1.1.4-124.77-source.tar.gz`. Use **License and credits** to save or share the source bundled with this beta. The public release is unchanged.

## Polyform Slicer 1.1.4 (124.76) · Private TestFlight beta

Release tag `v1.1.4-beta.12476` is reserved. This is an internal test build. Use **License and credits** in the app to save or share the matching source archive. The future public location is `https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-beta.12476/Polyform-Slicer-iOS-1.1.4-124.76-source.tar.gz`. Public downloads still refer to the earlier release.

- iPhone and iPad can now show a one-time reminder when an older paired Companion needs a manual upgrade. It waits until the signed update and matching installer are available and the printer is idle. Direct connections and offline exports work without Companion.
- Choose **Get Companion** for instructions or **Later** to dismiss the reminder. The download link remains in Settings. Keep your original Mac app while opening the numbered updater. On Windows, use Setup under the same account.
- On iPad, Prepare and Preview use a slimmer project panel. Expand it in Prepare if you need more room. The panel adapts to larger text and keeps all the H2C hotends accessible.

## Polyform Slicer 1.1.4 (124.75) · Private TestFlight beta

Release tag `v1.1.4-beta.12475` is reserved. This is an internal test build. Use **License and credits** in the app to save or share the matching source archive. The future public location is `https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-beta.12475/Polyform-Slicer-iOS-1.1.4-124.75-source.tar.gz`. Public downloads still refer to the earlier release.

- On iPad, select a printer in **Printers**. Slicer applies verified printer, nozzle, filament and color settings automatically. Check an existing project and try Undo. See [choosing colors and managing printers](../PRINTERS.md).
- Check that your saved printer reconnects. A new printer needs separate permission for files and printing. Existing mobile pairings should survive an update. The matching desktop betas are Mac 30 and Windows 124.75.
- On Device, check for a moving picture before opening full screen. Expand, zoom and return twice. Try the connection you normally use when away.
- An H2C hotend check now has a deadline and a retry option. Review your slot and nozzle before sending a job. A successful upload alone cannot confirm a print start.
- The analytics invitation appears on the first available launch screen. **Not Now** defers the choice until the next update. **Share Analytics** keeps your choice across updates. To stop sharing, turn off the one switch in Settings on iPad or Tools on iPhone. See the [privacy policy](../../PRIVACY.md).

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
