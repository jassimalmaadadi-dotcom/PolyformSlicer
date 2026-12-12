# Install or update Polyform Slicer Companion for Windows

[Download Setup 124.74](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/Polyform-Slicer-Companion-Windows-x64-Setup.exe) · [Portable ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/Polyform-Slicer-Companion-Windows-x64.zip) · [SHA-256 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/SHA256SUMS.txt)

On Windows 11 x64, run Setup from your Windows account and open **Polyform Slicer Companion** from Start. Windows may show **Unknown publisher** because this preview is unsigned. On Windows 11 ARM64, use the full portable x64 ZIP under emulation. Setup requires x64 Windows.

## Update build 124.73 in place

1. Stop Companion and exit it. Keep the existing installation in place.
2. Run Setup 124.74 under the same Windows account. Both releases use the same filename, so check the release and SHA-256 checksum before opening the file.
3. Open Companion from Start and check for **v0.1 Beta (124.74)**. Verify your saved printers, paired devices and **Start when I sign in** preference.

If Setup cannot recognize your installation, stop and check the installed build. Keep the existing app and saved profiles. Setup uses `%LOCALAPPDATA%\Programs\Polyform Slicer Companion`. Uninstall removes the application, shortcut and registration. Saved settings stay in `%LOCALAPPDATA%\PolyformSlicer Companion`. Uninstall clears a sign-in entry only if it points to the removed copy.

The previous upgrade from public 124.71 to 124.73 was tested on a Windows Server 2025 x64 VM with synthetic pairings and startup both enabled and disabled. Clean installation, upgrade from 124.73 and restart on Windows 11 x64 remain unverified for 124.74.

If an update is interrupted after the old app is removed, Setup may need to run again. Keep your saved profiles. [Previous release and recovery download](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.2-companion.12473)

## Build from the verified ZIP

Use MakeNSIS 3.13 and its matching data directory. The tested macOS compiler archive SHA-256 is `fb902fdc6f21f2d0dee4f78d6a1350263901624217ed2ae591b94d107e665a38`. This build requires no network once the compiler and the portable release ZIP are local.

```sh
python controller/windows/build_installer.py \
  --zip /path/to/PolyformSlicer-Companion-v0.1-Beta-Windows-x64.zip \
  --makensis /path/to/makensis --nsis-dir /path/to/share/nsis \
  --output /path/to/PolyformSlicer-Companion-Windows-x64-Setup.exe
```

The verifier can extract Setup with 7-Zip and compare each installed file against the ZIP. Standard NSIS adds an uninstaller and installer interface resources beside the identical product payload.

A signed release can sign the application executables, refresh the ZIP checksum manifest and rebuild Setup. NSIS supports signing the embedded uninstaller through `!uninstfinalize` before signing the outer installer. [NSIS compile-time commands](https://nsis.sourceforge.io/Docs/Chapter5.html)
