# Polyform Slicer Companion for Windows

[Download x64 Setup 124.74](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/Polyform-Slicer-Companion-Windows-x64-Setup.exe) · [Portable ZIP](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/Polyform-Slicer-Companion-Windows-x64.zip) · [SHA-256 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/SHA256SUMS.txt) · [Installer and upgrade guide](INSTALLER.md)

On Windows 11 x64, stop and exit Companion before upgrading from 124.73. Run Setup under the same Windows account without uninstalling first. Open **Polyform Slicer Companion** from Start, confirm build 124.74 and check your printers, pairings and sign-in preference. Windows may show **Unknown publisher** because this beta is unsigned. Extract the portable ZIP in full. Setup requires x64, and the portable app requires emulation on ARM. **This build has not been run on Windows 11.**

For remote setup, put the mobile device, computer and printer on the same local network. Select **Pair iPad**, **Pair iPhone** or **Pair another device** in Companion. On iPad open **Settings → Connection**; on iPhone open **Tools → Connection**. Select non-local setup and enter the six-digit code from Companion, not the printer’s LAN access code. Leave the computer awake and Companion running for use away from the printer.

Once set up, **Start when I sign in** is optional. Closing the window minimizes a running Companion. Use **Stop Companion** to stop serving the phone or tablet, then close the window to exit. The status window reports printer telemetry and relay availability independently. Keep-awake is active only while the app is serving. **Sign out devices** rotates the two Companion credentials so paired devices need a new code to use this PC.

The host supports Companion v3 one-code onboarding, Bambu SSDP discovery, vendor-anchored MQTT telemetry, resumable artifact uploads and the existing guarded LAN print and printer file workflows. The v3 WSS relay carries paired controller and printer connections. The mobile Camera button uses the printer’s own validated RTSPS endpoint for a compatible camera, directly at home or through the Companion when away.

The selected main printer uses the full controller workflow. Pair up to seven additional printers from the iPad for away access to their MQTT status and compatible cameras. Companion stores their private network addresses. Printer credentials and certificate verification stay with the mobile device. Signing out devices resets the additional-printer list. Remote APNs push delivery needs a separately provisioned provider and is unavailable in the Windows preview. The 124.73 installer passed clean install, launch and upgrade from 124.71 on a Windows Server 2025 x64 VM. Physical phone, printer, camera and away-route checks are still pending.

Setup values and access codes are encrypted by Windows DPAPI for the signed-in user. The app uses a private ACL under the user’s local application data. Pairing sessions are ephemeral and the application does not keep the six-digit code. The package includes a checksum manifest. The ZIP hash should be checked separately through a trusted copy of the build receipt.

## Run the packaged offline checks

From PowerShell in the extracted folder:

```powershell
$check = Start-Process ".\PolyformSlicer Companion.exe" -ArgumentList "--self-test" -Wait -PassThru
$check.ExitCode
Get-ChildItem "$env:TEMP\PolyformSlicer-Companion-self-test-*.json" |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1 | Get-Content
```

These checks use temporary setup state, Windows DPAPI, the native pairing library, loopback HTTPS, a synthetic immutable artifact transfer, additional-printer storage and a hidden Tk window. They do not contact a relay or printer. An exit code of zero means all checks passed.

## Build locally

The cross-builder takes local files and makes no network requests. From the source checkout root, provide:

- [Python Build Standalone](https://github.com/astral-sh/python-build-standalone/releases/tag/20261124) Windows x64 CPython 3.13.18 `install_only` bundle, SHA-256 `9c22438c8f107dc88505394a87a61aab3504d33d1ce4e22eb177381e5e9b244f`.
- [LLVM-MinGW macOS universal UCRT](https://github.com/mstorsjo/llvm-mingw/releases/tag/20261117), SHA-256 `98d340bbb8d46b09ad6886ffba88bd9d5415e131c316de48e6bd7647377446aa`.
- [OpenSSL 3.5.9](https://github.com/openssl/openssl/releases/tag/openssl-3.5.9), SHA-256 `603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a`.
- The exact Windows x64 CPython 3.13 wheels from `requirements-wheels.sha256`. The builder verifies each wheel’s filename and SHA-256.
- The approved 256×256 Windows icon at `controller/windows/Resources/CompanionIcon.png`. The launcher embeds this file’s exact bytes.

Use the LLVM-MinGW toolchain’s `bin` directory on the build PATH, then from the OpenSSL source folder:

```sh
perl Configure mingw64 --cross-compile-prefix=x86_64-w64-mingw32- no-shared no-tests no-apps
SOURCE_DATE_EPOCH=1704067200 make -j1 build_libs
```

Download the target wheels using a Python environment with pip:

```sh
python -m pip download --only-binary=:all: --platform win_amd64 --python-version 3.13 \
  --implementation cp --abi cp313 -r controller/windows/requirements.txt --dest /path/to/wheels
```

Assemble from the source checkout root with Python 3.11 or newer. Use the
Companion release operator’s relay hostname for a working setup. The reserved
`relay.example.test` hostname is suitable for a package that will only undergo
offline checks.

```sh
python controller/windows/build.py --python /path/to/python --wheels /path/to/wheels \
  --openssl /path/to/openssl-3.5.9 --toolchain /path/to/llvm-mingw/bin \
  --icon controller/windows/Resources/CompanionIcon.png --relay-host relay.example.test \
  --output /path/to/PolyformSlicer-Companion-v0.1-Beta-Windows-x64.zip
```
