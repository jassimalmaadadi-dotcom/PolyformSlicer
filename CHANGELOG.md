# Changelog

## Apple 1.1.0 build 124.65 · Mac Companion build 20

- Updated local printer setup and non-local Companion pairing on iPad and iPhone.
- Restored light and dark settings diagrams and infill pattern thumbnails.
- Added the signed and notarized Apple silicon Mac Companion download, its packaging recipe and corresponding source. Windows Companion remains available as source.

## v0.1 Beta

- Prepared the first public source layout for the iPad slicer, iPhone device interface, desktop Companions and relay.
- Added portable native build recipes, exact component version checks, third-party notices and an explicit source export that excludes private Git history and review evidence.
- Fixed clean-checkout test paths, made the repository test runner portable and consolidated Companion test discovery.
- Improved preview memory use and kept repeat slicing, project recovery, and print-package verification covered by regression checks.
- Added reproducible local packaging checks for Windows and separated operator configuration from the distributed source.

Release qualification and installation limits are documented for each platform. [Release notes](docs/release/RELEASE_NOTES.md) · [Known limitations](docs/release/KNOWN_LIMITATIONS.md)
