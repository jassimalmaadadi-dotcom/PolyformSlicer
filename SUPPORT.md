# Polyform Slicer Support

Polyform Slicer prepares and slices 3D printing projects on iPad. On iPhone it monitors and controls compatible printers. The apps require iPadOS 26 or iOS 26 or later.

## Install Companion

**Mac** requires Apple silicon and macOS 14 or later. Unzip the Mac download, move **Polyform Slicer Companion** to **Applications**, and open it.

**Windows** requires Windows 11 on an x64 PC. Open the Windows Setup download, then start **Polyform Slicer Companion** from the Start menu. Windows may show **Unknown publisher** because this beta installer is unsigned. If you need to verify the file, compare its SHA-256 with the checksum for the same filename. [Downloads and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.0-beta.12470) · [Windows setup and uninstall](controller/windows/INSTALLER.md)

## Connect your printer

- **First setup.** Open **Settings** on iPad or **Tools** on iPhone. Under **Printers**, tap **Connection** or **Set up your printer**. Start on the printer’s network and allow Local Network access when asked.
- **Printer missing.** Check that the printer is awake and on the same network. Check its LAN settings, then select it again. Use **Manual** in the connection screen if discovery does not find it.
- **Which code?** The printer’s LAN page supplies an eight-character access code. The Companion on the computer supplies six digits when you pair the mobile device. If the temporary pairing code expires, request another in Companion.
- **Laptop visible, six-digit entry unavailable.** On a first setup, tap the printer setup action and enter the eight-character code shown on the printer. If the printer is missing, use Manual with the address shown on its screen. When printer verification succeeds, select the computer in **Pair a computer**. Tap the keypad or **Type the six-digit code**. If the computer already has a verified printer, select the computer to pair with that setup.
- **Pairing a second device.** In Companion choose the pairing action for the other device. Open connection settings on that iPad or iPhone and enter the newly displayed code. The first device keeps its pairing.
- **Add non-local access to an already connected printer.** Open **Connection** for that printer, tap **Set up non-local access**, and enter the six digits from Companion. Start while the printer, computer, and phone or iPad are on the same network.
- **Works locally, stops on another network.** Confirm the paired computer is awake and online, Companion is running, and the computer can still reach the printer. A Mac setup window can close while Companion continues running.
- **Start over.** Use **Reset connection** in connection settings and follow the confirmation on screen.

[Illustrated in-app setup and written connection steps](README.md#connect-a-printer) · [Try the sample project on iPad](README.md#try-your-first-slice)

## Get help

Email [info@polyform.qa](mailto:info@polyform.qa). Include whether you are using iPhone or iPad, the app version and build from Settings, the printer model, and what you expected to happen. For a general bug with no private information, use the [public issue tracker](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/issues).

Keep printer access codes, serial numbers, connection addresses, private projects, and pairing screenshots out of public reports. To report a vulnerability privately, use [GitHub's private reporting form](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/security/advisories/new).

[Privacy policy](PRIVACY.md)
