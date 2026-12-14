# Polyform Slicer Support

Polyform Slicer prepares and slices 3D printing projects on iPad. On iPhone it monitors and controls compatible printers. The apps require iPadOS 26 or iOS 26 or later.

## Install Companion

**Mac** requires Apple silicon and macOS 14 or later. For a new installation, unzip the download, move **Polyform Slicer Companion 31.app** to **Applications** and open it.

**Updating a paired Mac** requires keeping the original app. Finish active jobs and transfers and quit the original window. Move **Polyform Slicer Companion 31.app** to **Applications** as a separate app. Cancel if Finder offers to replace anything. Open the numbered app and review both build numbers. Choose **Install Update**, then **Show Updated App**. Quit the numbered app and open the app in its original location. If a check fails, keep both apps and your setup. Check that the old app opens before retrying.

**Windows** requires Windows 11 on an x64 PC. For an upgrade from 124.74 or 124.75, stop and exit Companion and leave the existing installation in place. Run Setup 124.76 under the same account, then start **Polyform Slicer Companion** from the Start menu. Windows may show **Unknown publisher** because this beta installer is unsigned. Build 124.76 has not been run on Windows 11. If you need to verify the file, compare its SHA-256 with the checksum for the same filename. [Downloads and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.4-companion.12476) · [Windows setup and uninstall](controller/windows/INSTALLER.md)

## Connect your printer

- **First setup.** Open **Settings** on iPad or **Tools** on iPhone. Under **Printers**, tap **Connection** or **Set up your printer**. Start on the printer’s network and allow Local Network access when asked.
- **Printer missing.** Check that the printer is awake and on the same network. Check its LAN settings, then select it again. Use **Manual** in the connection screen if discovery does not find it.
- **Which code?** The printer’s LAN page supplies an eight-character access code. The Companion on the computer supplies six digits when you pair the mobile device. If the temporary pairing code expires, request another in Companion.
- **Use a paired printer away from home.** Open **Connection** for that printer, tap **Set up away access**, and enter the six digits from Companion. Start while the printer, computer, and phone or iPad are on the same network.
- **Works locally, stops on another network.** Confirm the paired computer is awake and online, Companion is running, and the computer can still reach the printer. A Mac setup window can close while Companion continues running.
- **Start over.** Use **Reset connection** in connection settings and follow the confirmation on screen.

[Illustrated in-app setup and written connection steps](README.md#connect-a-printer) · [Try the sample project on iPad](README.md#try-your-first-slice)

## When printing stops

Check the printer model, app and Companion build, selected route, and last completed step. A saved pairing, a fresh printer report, an uploaded file and a confirmed start are separate checks. If the printer is visible but its status is old, wait for a fresh report before matching slots. Check that the selected nozzle and material still match. If a command may have been received, check the printer before another attempt.

Use **Give Feedback** or **Report a Bug** in iPad Settings or iPhone Tools. Review the draft before sending. The address can be copied if an email app is unavailable. Include the public error code and the last successful step. Omit private printer details.

## Get help

Email [info@polyform.qa](mailto:info@polyform.qa). Include whether you are using iPhone or iPad, the app version and build from Settings, the printer model, and what you expected to happen. For a general bug with no private information, use the [public issue tracker](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/issues).

Keep printer access codes, serial numbers, connection addresses, private projects, and pairing screenshots out of public reports. To report a vulnerability privately, use [GitHub's private reporting form](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/security/advisories/new).

[Privacy policy](PRIVACY.md)
