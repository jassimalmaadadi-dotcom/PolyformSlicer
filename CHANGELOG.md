# Changelog

## Unreleased 1.1.3 candidate

See the [combined mobile and Companion release notes](docs/release/RELEASE_NOTES.md) for the proposed changes and current public downloads.

## Apple 1.1.1 build 124.71

- Guide first-time Companion pairing when a printer still needs verification. Add desktop downloads and support email drafts to both mobile interfaces.
- Show reported printer status beside iPhone progress. Offer actions for supported warnings after rechecking the printer, job and warning.
- Add zoom, pan and reset to the full-screen iPhone camera in portrait and landscape.

## Apple 1.1.0 build 124.70 · Mac Companion build 26

- Standardize the app names as Polyform Slicer and Polyform Slicer Companion.
- Keep saved pairing and printer setup when updating Companion for Mac or Windows.
- Provide matching source archives with the notarized Mac download and the unsigned Windows setup and portable ZIP.

## Apple 1.1.0 build 124.69 · Mac Companion build 25

- Add non-local access from the connection screen of a printer that already works locally.
- Pair your iPad or iPhone with Companion using its six-digit code. The connection screen shows when the computer is paired and offers to pair again.
- Publish the notarized Mac Companion build 25 and the unsigned Windows 11 x64 installer and portable ZIP with their matching source archives.

## Companion multi-printer beta for mobile build 124.68

- Connection details shows the saved printers, fresh printer status, and each paired device’s selection.
- iPad and iPhone keep their own saved printers. Shared entries stay listed until the last device removes them.
- Mac build 24 and the Windows x64 installer and portable ZIP are available with matching source archives.

## Apple 1.1.0 build 124.65 · Mac Companion build 20

- Updated local printer setup and non-local Companion pairing on iPad and iPhone.
- Restored light and dark settings diagrams and infill pattern thumbnails.
- Added the signed and notarized Apple silicon Mac download and the unsigned Windows 11 x64 installer, with their packaging recipes and corresponding source.

## v0.1 Beta

- Prepared the first public source layout for the iPad slicer, iPhone device interface, desktop Companions and relay.
- Added portable native build recipes, exact component version checks, third-party notices and an explicit source export that excludes private Git history and review evidence.
- Fixed clean-checkout test paths, made the repository test runner portable and consolidated Companion test discovery.
- Improved preview memory use and kept repeat slicing, project recovery, and print-package verification covered by regression checks.
- Added reproducible local packaging checks for Windows and separated operator configuration from the distributed source.

Release qualification and installation limits are documented for each platform. [Release notes](docs/release/RELEASE_NOTES.md) · [Known limitations](docs/release/KNOWN_LIMITATIONS.md)
