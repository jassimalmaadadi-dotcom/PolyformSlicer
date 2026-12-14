# Polyform Slicer release notes

## Polyform Slicer 1.1.4 (124.79) and Companion

[Mobile source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.4-beta.12479) · [Mac 31 and Windows 124.76 downloads, setup and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.4-companion.12476)

The iPad update improves Direct LAN setup, AMS refresh and syncing a project to the connected printer. On iPhone and iPad, the Companion notice explains optional remote setup. App Store availability is separate from this source release.

Mac 31 is signed and notarized for Apple silicon. Windows Setup 124.76 is an unsigned x64 beta, with native Windows 11 verification pending. Install with the same computer account to retain pairing. Automatic updates require the new Mac app or Windows Setup, with updates enabled. Portable Windows copies still need manual updates.

## Mac Companion 29 beta

[Signed Mac ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/Polyform-Slicer-Companion-macOS-arm64-build29.zip) · [Mac source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/Polyform-Slicer-Companion-macOS-build29-source.tar.gz) · [Mac checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/SHA256SUMS-macOS.txt)

Leave your existing installation in place. Open the separate numbered app and follow the [update and recovery instructions](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.3-companion.12474). Clean setup, upgrade from 28 and restart passed on a local Apple silicon virtual Mac with synthetic data. Live printer and remote pairing behavior remain unverified.

## Windows Companion 124.74 beta

[Windows Setup, portable ZIP, matching source and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.3-companion.12474) · [Upgrade guide](../../controller/windows/INSTALLER.md)

Windows Companion now checks filament and nozzle assignments before a reviewed print and distinguishes an upload from a confirmed start. Check the printer before retrying an uncertain job. Polyform Slicer 1.1.2 and Mac Companion 28 remain available.

The unsigned packages rebuilt byte for byte. Software checks covered 16 printer profiles. Build 124.74 has not been run on Windows 11. Clean installation, upgrades, pairing retention, restart and physical printing remain unverified.

## Companion for 1.1.2 (124.73)

[124.73 downloads, source and checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.2-companion.12473) · [Matching iPhone/iPad source](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.2-beta.12473)

The desktop packages in this release were Mac build 28 (signed and notarized) and Windows build 124.73 (unsigned Setup or portable ZIP). Clean installation and in-place upgrade checks passed with synthetic settings and pairings. Printer compatibility changes were verified in software; physical printing has not been verified.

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
