# Polyform Slicer 1.1.2 · Apple build 124.73

Release tag `v1.1.2-beta.12473`. Mac Companion is v0.1 Beta build 27. Windows Companion is v0.1 Beta build 124.71.

## Downloads

- **Apple silicon Mac, macOS 14 or later.** Unzip the notarized download, move **Polyform Slicer Companion** to **Applications**, then open it. [Mac Companion build 27](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-macOS-arm64-build27.zip)
- **Windows 11 x64 PC.** Run Setup and open **Polyform Slicer Companion** from Start, or extract the complete portable ZIP before opening it. This beta is unsigned. Windows may display **Unknown publisher**. [Windows Setup](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-x64-Setup.exe) · [Portable ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-x64.zip) · [Windows installation guide](../../controller/windows/INSTALLER.md)
- **Source and notices.** [Apple 1.1.2 build 124.73 corresponding source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.2-beta.12473/Polyform-Slicer-iOS-1.1.2-124.73-source.tar.gz) · [Mac Companion source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-macOS-build27-source.tar.gz) · [Windows Companion source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-124.71-source.tar.gz) · [Project license](../../LICENSE) · [Third-party notices](../../THIRD_PARTY_NOTICES.md)
- **Checksums.** For the Apple source archive use the [124.73 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.2-beta.12473/SHA256SUMS.txt). For the existing Companion downloads use the [124.71 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/SHA256SUMS.txt)

## Changes in Apple build 124.73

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
