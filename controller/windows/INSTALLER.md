# Install or update Polyform Slicer Companion for Windows

[Download Setup 124.73](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.2-companion.12473/Polyform-Slicer-Companion-Windows-x64-Setup.exe) · [Portable ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.2-companion.12473/Polyform-Slicer-Companion-Windows-x64.zip) · [SHA-256 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.2-companion.12473/SHA256SUMS.txt)

Run Setup from your Windows account on an x64 PC, then open **Polyform Slicer Companion** from Start. Windows may show **Unknown publisher**; this installer is unsigned. Windows 11 on ARM can run the portable x64 app under emulation, but not the installer.

## Update build 124.71 in place

1. On the existing account, stop Companion and exit it.
2. Run the new 124.71 Setup under the same Windows account. Do not uninstall first; both versions have the same installer filename, so check the download’s release and hash.
3. Open Companion from Start. Verify your printers, pairings and **Start when I sign in** setting are still there.

The exact upgrade from public build 124.71 was tested on a Windows Server 2025 x64 VM with synthetic pairs. If Setup cannot recognize your existing installation, stop instead of deleting its folder or saved profiles. Uninstall removes the app and Start shortcut, not the saved settings under your account. It clears a sign-in entry only when it points to the removed copy.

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
