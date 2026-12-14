# Polyform Slicer Companion v0.1 Beta for Windows

Private beta for Polyform Slicer 1.1.4. Use the supplied Setup or portable ZIP and check its SHA-256 against the accompanying checksum file. This build is unsigned. For installation and updates, see `controller/windows/INSTALLER.md` in the supplied source archive.

Reserved Setup URL for a future release (unpublished)

`https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/Polyform-Slicer-Companion-Windows-x64-Setup.exe`

On Windows 11 x64, run Setup from your Windows account and open **Polyform Slicer Companion** from Start. Windows may display **Unknown publisher** because the preview is unsigned. To update 124.74 or the 124.75 beta, stop and exit Companion, leave it installed and run Setup 124.76 under the same account. Afterward, check the **v0.1 Beta (124.76)** label, your saved printers, device pairings and sign-in preference. On Windows 11 ARM64 use the portable x64 app under emulation. Setup requires x64 Windows.

**Automatic updates** are on by default for installations made with Setup. You can turn them off in **Help** or **Connection details and settings**. **Check for Updates** works with automatic updates off and asks before installing. The update status appears beside the current version. When an update is available, Companion verifies the signed release information and downloads the matching package. It waits for setup, transfers and print activity to finish before restarting. You keep your printers, paired devices, preferences and sign-in choice.

Automatic updates need the registered Windows x64 installation. A portable copy stays in the folder you chose and does not replace itself. Move to the Setup edition under the same Windows account to enable automatic updates. If you previously enabled sign-in launch in a portable copy, enable it again from the installed app.

For a portable build, extract the entire ZIP to a folder owned by your Windows account and open `Polyform Slicer Companion.exe` beside its runtime. Both distributions include Python and the app dependencies. If you keep a portable copy in a new location, turn on **Start when I sign in** in the new copy to use it at login.

Choose **Pair iPad** or **Pair iPhone** on the PC. Keep your PC, mobile device and printer on the same private network for setup. Open **Settings → Connection** on iPad or **Printer → Set up** or **Connection** on iPhone. Choose **Away from home** or **Set up away access** and enter the six-digit pairing code shown on your PC. The printer’s LAN access code is separate. Keep your PC awake and Companion running while away. Older versions call it non-local access. Direct connections on the same network and offline USB export on iPad work without Companion. The app can accept an existing printer from the mobile device or find one on the local network. For manual setup, the printer screen provides its IP address, serial number and access code. Windows Firewall must allow Companion’s bundled interpreter on your private network for local pairing.

Once set up, **Start when I sign in** is optional. Closing the window minimizes a running Companion. Use **Stop Companion** to stop serving the phone or tablet, then close the window to exit. The iPad and iPhone rows show **Connected** during communication and **Paired · Offline** when a previously confirmed device is away. On older setups, open Polyform Slicer on each device once to confirm its pairing with this PC. To add or replace a device, choose **Pair another device**. It appears on the main screen when neither device row offers **Pair**, and in **Connection details and settings** otherwise. Open **Connection details and settings** to see all saved printers, their status, which printer each device selected, and whether non-local access is ready. Printers remain listed when updates stop. A dash in **Selected on** means Companion has no current selection to show for that printer. Keep-awake is active only while the app is serving. **Sign out devices** rotates the two Companion credentials so paired devices need a new code to use this PC.

The host supports Companion v3 one-code onboarding, Bambu SSDP discovery, vendor-anchored MQTT telemetry, resumable artifact uploads and the existing guarded LAN print and printer file workflows. The v3 WSS relay carries paired controller and printer connections. The mobile Camera button uses the printer’s own validated RTSPS endpoint for a compatible camera, directly at home or through the Companion when away.

The selected main printer uses the full controller workflow. Each iPad or iPhone can save its main printer and up to seven additional printers. Companion shows the combined list. Companion tracks each device’s saved printers separately. If both save the same printer, either can remove its own entry while the other keeps access. Additional printers initially support status and compatible cameras. To enable printing and file access, select the additional printer on this PC, choose **Add printer**, enter its LAN access code and choose **Enable printing and files**. Companion verifies that printer and saves its credentials separately using Windows DPAPI. Your main printer and mobile pairings stay in place. Signing out devices resets the additional-printer list. Remote APNs push delivery needs a separately provisioned provider and is unavailable in the Windows preview. Hosted Windows tests exercise the packaged six-digit exchange with a loopback client, launch at sign-in, background access and reconnection after the process restarts. They run the installed app on Windows Server 2025 x64 and the portable x64 app under Windows 11 ARM64 emulation. A clean Windows 11 x64 PC, a physical mobile device and a printer are still needed to verify local and away access, camera behavior and reconnection after a full PC restart.

Setup values and access codes are encrypted by Windows DPAPI for the signed-in user. The app uses a private ACL under the user’s local application data. Pairing sessions are ephemeral and the application does not keep the six-digit code. The package includes a checksum manifest. The ZIP hash should be checked separately through a trusted copy of the build receipt.

The installation includes the project license, Windows runtime notices, the matching project source URL and the source of the bundled zeroconf library. Project license in `LICENSE` · [Windows runtime notices](RUNTIME-NOTICES.md) · [Corresponding source](CORRESPONDING-SOURCE.md)

## Run the packaged offline checks

From PowerShell in the extracted folder:

```powershell
$check = Start-Process ".\Polyform Slicer Companion.exe" -ArgumentList "--self-test" -Wait -PassThru
$check.ExitCode
Get-ChildItem "$env:TEMP\Polyform-Slicer-Companion-self-test-*.json" |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1 | Get-Content
```

These checks use temporary setup state, Windows DPAPI, the native pairing library, loopback HTTPS, a synthetic immutable artifact transfer, additional-printer storage and a hidden Tk window. They do not contact a relay or printer. An exit code of zero means all checks passed.

## Build locally

The cross-builder takes local files and makes no network requests. From the source checkout root, provide:

- [Python Build Standalone](https://github.com/astral-sh/python-build-standalone/releases/tag/20261124) Windows x64 CPython 3.13.18 `install_only` bundle, SHA-256 `9c22438c8f107dc88505394a87a61aab3504d33d1ce4e22eb177381e5e9b244f`.
- [LLVM-MinGW macOS universal UCRT](https://github.com/mstorsjo/llvm-mingw/releases/tag/20261117), SHA-256 `98d340bbb8d46b09ad6886ffba88bd9d5415e131c316de48e6bd7647377446aa`.
- [OpenSSL 3.5.9](https://github.com/openssl/openssl/releases/tag/openssl-3.5.9), SHA-256 `603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a`.
- The exact Windows x64 CPython 3.13 wheels from `requirements-wheels.sha256`, plus `zeroconf-0.154.0.tar.gz` in the same wheels directory. The builder verifies the wheels and the source archive. The zeroconf source SHA-256 is `830315497af9bbd75924c2218cd3b64f0bde0e808ee316aabb5d9288836c0c43`. [Exact source archive](https://files.pythonhosted.org/packages/d6/dd/b1eb6a87dc0376289fb78c13231c4702797da49dd0da062c5d46a4cff865/zeroconf-0.154.0.tar.gz)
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
  --output /path/to/Polyform-Slicer-Companion-Windows-x64.zip
```
