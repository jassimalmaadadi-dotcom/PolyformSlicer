# Install or update Polyform Slicer Companion for Windows

Windows x64 beta for Polyform Slicer 1.1.4. Use the supplied Setup or portable ZIP and check its SHA-256 against the accompanying checksum file. This build is unsigned.

The Setup link in the packaged guide points to this release even though the guide was prepared during beta testing.

`https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/Polyform-Slicer-Companion-Windows-x64-Setup.exe`

On Windows 11 x64, run Setup from your Windows account and open **Polyform Slicer Companion** from Start. Windows may show **Unknown publisher** because this preview is unsigned. On Windows 11 ARM64, use the full portable x64 ZIP under emulation. Setup requires x64 Windows.

## Update 124.74 or the 124.75 beta in place

1. Wait for all prints and transfers to finish. Stop Companion and exit it. Keep the existing installation in place.
2. Run Setup 124.76 under the same Windows account. Both releases use the same filename, so check the release and SHA-256 checksum before opening the file.
3. Open Companion from Start and check for **v0.1 Beta (124.76)**. Verify your saved printers, paired devices and **Start when I sign in** preference.

If Setup cannot recognize your installation, stop and check the installed build. Keep the existing app and saved profiles. Setup uses `%LOCALAPPDATA%\Programs\Polyform Slicer Companion`. Uninstall removes the application, shortcut and registration. Saved settings stay in `%LOCALAPPDATA%\PolyformSlicer Companion`. Uninstall clears a sign-in entry only if it points to the removed copy.

If setup was interrupted, rerun the same Setup under the same Windows account. It checks the previous files against the original installer and ZIP before restoring them or completing an interrupted replacement. Keep the previous files and saved profile in place.

## Automatic updates after 124.76

A registered x64 installation checks a fixed release feed one minute after launch and every six hours while running, including while minimized. **Automatic updates** is on by default. Change it from **Help** or **Connection details and settings**. **Check for Updates** asks before installing and also works with the switch off. Portable copies require a manual update.

A newer build requires a valid, unexpired signed offer for Windows x64, the matching ZIP digest, compatible client, relay and data versions, and an intact installed payload. The ZIP carries the exact Setup uninstaller. Automatic restarts wait for an idle window and block on setup, active or unresolved jobs, stale main-printer reports, uploads, printer storage activity and relay or local requests. A stopped service keeps its paused preference. If Companion cannot establish that activity has settled, it waits. Finish any outstanding review in Companion and make sure your printer is reachable.

The private updater stages the verified release outside Programs. It keeps the previous installation and a temporary encrypted settings snapshot during activation. It updates the registered display version while the Start shortcut and sign-in command keep their existing paths. A temporary per-user RunOnce entry recovers interrupted swaps at the next sign-in. Launcher and authenticated local controller checks precede activation of a running service. A failed check restores the previous installation and settings and restarts it. Use **Check for Updates** to retry after a failed update.

The release feed signature is separate from Windows Authenticode. Setup and the launchers are unsigned.

The previous upgrade from public 124.71 to 124.73 was tested on a Windows Server 2025 x64 VM with synthetic pairings and startup both enabled and disabled. Clean installation, upgrade from 124.74 and restart on Windows 11 x64 remain unverified for 124.76.

## Build from the verified ZIP

Use MakeNSIS 3.13 and its matching data directory. The tested macOS compiler archive SHA-256 is `fb902fdc6f21f2d0dee4f78d6a1350263901624217ed2ae591b94d107e665a38`. This build requires no network once the compiler and the portable release ZIP are local.

```sh
python controller/windows/build_installer.py \
  --zip /path/to/Polyform-Slicer-Companion-Windows-x64.zip \
  --makensis /path/to/makensis --nsis-dir /path/to/share/nsis \
  --output /path/to/Polyform-Slicer-Companion-Windows-x64-Setup.exe
```

To assemble the update archive, extract the matching Setup first. Pass the exact folder containing its uninstaller and checksum CSV.

```sh
python controller/windows/build_update.py --zip /path/to/Polyform-Slicer-Companion-Windows-x64.zip \
  --installed /path/to/extracted-product --output /path/to/Polyform-Slicer-Companion-Windows-x64-Update.zip
```

The assembler compares every installed payload against the portable manifest, refuses extra files and preserves the uninstaller. Use the resulting archive's size and digest in the signed manifest for the release.

The verifier can extract Setup with 7-Zip and compare each installed file against the ZIP. Standard NSIS adds an uninstaller and installer interface resources beside the identical product payload.

A signed release can sign the application executables, refresh the ZIP checksum manifest and rebuild Setup. NSIS supports signing the embedded uninstaller through `!uninstfinalize` before signing the outer installer. [NSIS compile-time commands](https://nsis.sourceforge.io/Docs/Chapter5.html)
