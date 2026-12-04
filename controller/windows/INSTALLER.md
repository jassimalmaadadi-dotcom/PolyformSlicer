# PolyformSlicer Companion v0.1 Beta installer

Download the unsigned [Windows x64 Setup executable](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12469/PolyformSlicer-Companion-Windows-x64-Setup.exe) and verify it with the [published SHA-256 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12469/SHA256SUMS.txt). The installed app displays Companion v0.1 Beta (124.69).

Open the downloaded Setup executable on a Windows 11 x64 PC. Choose **PolyformSlicer Companion** from the Start menu after setup. The installer uses your Windows account and includes the same application and runtime as the portable ZIP.

Setup uses `%LOCALAPPDATA%\Programs\PolyformSlicer Companion`. It pauses if Companion is already running or if that installation folder is occupied. To replace an installation, stop Companion in its window, close it, and use **Installed apps** in Windows Settings to uninstall it. Setup leaves app launch and sign-in preferences to you.

Uninstall removes the installed application, its shortcut, and its registration. Companion’s setup and printer credentials remain under your account in `%LOCALAPPDATA%\PolyformSlicer Companion`. Uninstall clears a sign-in entry when it points to the copy being removed.

This is an unsigned preview. Hosted Windows Server 2025 x64 checks exercise Setup, the Start menu shortcut and uninstall with a disposable user profile. Windows 11 ARM64 checks exercise the portable x64 app under emulation. Acceptance on a Windows 11 x64 PC with a paired mobile device and printer remains pending.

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
