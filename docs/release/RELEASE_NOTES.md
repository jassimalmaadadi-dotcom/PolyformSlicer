# Polyform Slicer v0.1 Beta

**Release tag** `v0.1.0-beta`

**Beta status** · Source prerelease.

Polyform Slicer brings project preparation, slicing and toolpath preview to iPad. Its iPhone interface provides printer monitoring and controls. The Mac and Windows Companions pair with a mobile device using one code and support local and non-local access.

## Included workflows

- Import, arrange, edit and slice projects on iPad. Review layers, materials, nozzle assignments and print-package readiness.
- Save independent editable projects and sliced packages to Files. Existing copies survive filename collisions.
- Monitor jobs and supported controls from an iPhone. The phone opens directly into the printer interface.
- Pair a supported printer through a desktop Companion. Use the same mobile setup on a Mac or Windows PC. The release operator configures the relay for non-local access.

## Installing the beta

To build the iPad and iPhone app, use an Apple silicon Mac and follow the Apple build steps. The build guide also links to the Mac Companion instructions and the Windows x64 toolchain and packaging guide. Build from source for this beta. [Build guide](BUILD.md)

## Known limitations and upcoming work

The next qualification steps include installing on a clean Windows PC, verifying a notarized Mac download, and testing iPad upgrades and external Files providers on physical hardware. This beta updates the image and font libraries and includes fixes for glTF, FBX and STEP imports. Signed installers and the exact license record for their linked binaries are still pending. [Platform limitations](KNOWN_LIMITATIONS.md)

To report a beta issue, include the platform, build number and steps that reproduce it. Keep access codes and personal project files private. [Contributing](../../CONTRIBUTING.md)
