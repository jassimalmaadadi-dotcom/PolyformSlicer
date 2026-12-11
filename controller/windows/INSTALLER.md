# Polyform Slicer Companion v0.1 Beta installer

Download the unsigned Windows x64 Setup asset and its checksum from the customer beta release. The installed executable displays Companion v0.1 Beta (124.73). The project source and checksums are available with the installer. [Release downloads](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.2-companion.12473)

Open the downloaded Setup executable on a Windows 11 x64 PC. Choose **Polyform Slicer Companion** from the Start menu after setup. The installer uses your Windows account and includes the same application and runtime as the portable ZIP.

Setup uses `%LOCALAPPDATA%\Programs\Polyform Slicer Companion`. To update an installed 124.71 copy, stop Companion, close it, then run Setup from the same Windows account. Setup keeps your saved printers, paired devices and existing sign-in preference. If Setup finds an unknown installation or occupied destination it stops and explains how to continue.

Uninstall removes the installed application, its shortcut, and its registration. Companion’s setup and printer credentials remain under your account in `%LOCALAPPDATA%\PolyformSlicer Companion`. Uninstall clears a sign-in entry when it points to the copy being removed.

This is an unsigned preview. The release validation covers clean installation, Start menu launch, uninstall and upgrade from 124.71 with startup both on and off on Windows Server 2025 x64. On Windows 11 ARM64 use the x64 portable ZIP under emulation. Setup is for x64 Windows. Acceptance on a Windows 11 x64 PC with a paired mobile device and printer remains pending.

## Build from the verified ZIP

Use MakeNSIS 3.13 and its matching data directory. The tested macOS compiler archive SHA-256 is `fb902fdc6f21f2d0dee4f78d6a1350263901624217ed2ae591b94d107e665a38`. This build requires no network once the compiler and the portable release ZIP are local.

```sh
python controller/windows/build_installer.py \
  --zip /path/to/Polyform-Slicer-Companion-Windows-x64.zip \
  --makensis /path/to/makensis --nsis-dir /path/to/share/nsis \
  --output /path/to/Polyform-Slicer-Companion-Windows-x64-Setup.exe
```

The verifier can extract Setup with 7-Zip and compare each installed file against the ZIP. Standard NSIS adds an uninstaller and installer interface resources beside the identical product payload.

A signed release can sign the application executables, refresh the ZIP checksum manifest and rebuild Setup. NSIS supports signing the embedded uninstaller through `!uninstfinalize` before signing the outer installer. [NSIS compile-time commands](https://nsis.sourceforge.io/Docs/Chapter5.html)
