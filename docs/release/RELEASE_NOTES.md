# PolyformSlicer 1.1.0 · Apple build 124.65

Release tag `v1.1.0-beta.12465`. Mac Companion uses its own component version, v0.1 Beta (build 20). The previous source prerelease was `v0.1.0-beta`.

## Downloads

- **Apple silicon Mac, macOS 14 or later.** Download `PolyformSlicer-Companion-macOS-arm64-build20.zip`, unzip it, move **PolyformSlicer Companion** to **Applications**, then open it. The extracted app passed Developer ID signature verification, stapled notarization validation, Gatekeeper assessment and the Companion installation check.
- **Corresponding source.** Download `PolyformSlicer-1.1.0-build-124.65-source.tar.gz` for the Apple app, Mac and Windows Companions, relay, pinned dependency instructions and the Mac release packaging recipe.
- **Checksums.** Save `SHA256SUMS.txt` beside both downloads. On Mac, run `shasum -a 256 -c SHA256SUMS.txt` from that folder. Both filenames should report `OK`.
- **Windows 11 x64.** The Windows Companion is available as source for this release. Follow the Windows build instructions to create a local build. [Windows guide](../../controller/windows/README.md)

[Release downloads](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.0-beta.12465)

## Changes

- Choose **Local connection** to connect directly to the printer on its network. Choose **Non-local connection** to pair with a Companion. Setup identifies the printer’s eight-character LAN access code and the computer’s six-digit pairing code.
- On iPad, open **Settings → Connection**. On iPhone, open **Tools → Connection**. Both offer a reset path when you need to start setup again. [Connection guide](../../README.md#connect-a-printer)
- On Mac, **Finish setup** closes the setup window. The Companion keeps running, and reopening it shows its current status.
- The iPad settings include 30 infill pattern thumbnails and 39 setting diagrams in light and dark appearances.

[Build instructions](BUILD.md) · [Platform limitations](KNOWN_LIMITATIONS.md) · [Support](../../SUPPORT.md)
