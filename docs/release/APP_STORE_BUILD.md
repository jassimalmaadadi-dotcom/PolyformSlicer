# Polyform Slicer for the App Store

The iPhone and iPad share the Studio target. Its Apple marketing and display version is 1.1.1 and its build number is 124.71. XcodeGen reads these settings from `Studio/project.yml`. The signed archive must report `1.1.1` for both `CFBundleShortVersionString` and `StudioReleaseVersion`, and `124.71` for `CFBundleVersion`. The iPad supports both landscape orientations. All iPhone screens, including the full-screen camera, are portrait-only.

The [Apple source archive](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-iOS-1.1.1-124.71-source.tar.gz) contains the native adapters, pinned source coordinates, patches, build recipes, notices, and an integrity receipt. From its extracted root, verify the receipt with `python3 scripts/release/public_source.py verify .` before building. Follow the [native build instructions](NATIVE_BUILD.md) for the device or simulator. Xcode, pinned third-party downloads, and the signing credentials for your own signed builds are supplied separately.

Desktop Companion has its own release numbers. The distributed Mac build 26 and Windows build 124.70 are linked with their respective source in the [release notes](RELEASE_NOTES.md).

[Project license](../../LICENSE) · [Third-party notices](../../THIRD_PARTY_NOTICES.md) · [Support](../../SUPPORT.md) · [Privacy policy](../../PRIVACY.md)
