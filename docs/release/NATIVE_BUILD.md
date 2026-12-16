# Native builds

The Studio target is one universal app. It opens the slicer on iPad and the printer client on iPhone. The About screen shows the Apple marketing version **1.1.2** and build **124.73**.

Use an Apple silicon Mac with Xcode 27, the iOS 27 SDK, CMake 4, Ninja, XcodeGen 2.46 and Python 3.12 (the interpreter used for verification). Run these commands from the repository root. The iOS targets use arm64 and iOS 26.0 deployment. The commands build unsigned apps.

## Native engine and resources

```sh
python3 scripts/native-build.py fetch
python3 scripts/native-build.py configure-deps --platform macos
python3 scripts/native-build.py deps --platform macos
python3 scripts/native-build.py core --platform macos \
  --target StudioHost --target StudioSettingsSchemaTests \
  --target StudioProfileTests --target StudioDocumentTests
```

The source fetch pins Bambu Studio 2.9.1.70 at `56a57d00a591360cf41bf21383915ee5bf357be5`. The dependency recipes use the separately pinned upstream revision `47a13eeb1d9af65ef2371e361c856e21d4f6ca72` that supplied the original qualified dependency closure. The build applies the tracked platform and performance patches to a separate checkout. The unmodified 2.9.1.70 checkout supplies profiles, notices, machine descriptions and calibration resources. The scripts accept an explicit `STUDIO_UPSTREAM_SOURCE` path to the same clean revision and `--build-directory` for generated files.

The Apple bundle adds the official P3C presets and device description from Bambu Studio 2.9.2.65 at `7aff212e8ab491fb29065973e65de5e5fe0918b8`. Staging preserves the P3C's official inheritance through hidden templates where it needs newer shared values. The base engine remains on 2.9.1.70. The tracked maintenance patch adds engine fixes to this baseline. The second pin supplies the OpenMeshCraft recipe and the stock field updates listed in scripts/stage-resources.py. Run fetch-profiles again for an older sparse checkout. Use a fresh build directory and rebuild the dependencies when migrating from the earlier Boolean library. The resource manifest records affected profiles and keys. `fetch` prepares the separate profile checkout under `build/native/p3c-profiles`. Run `python3 scripts/native-build.py fetch-profiles` to prepare or refresh it for an existing native build. The renderer and Xcode resource stage read local files. A direct Xcode build or `scripts/check.py --app` can use `STUDIO_P3C_PROFILE_SOURCE` to point to a clean checkout at the same profile pin. The native build wrapper forwards both local source paths when using `--build-directory`.

Toolchain and dependency recipes are in `core/native-build/`. Each target gets its own dependency prefix and build graph under `build/native/`. Run heavy builds one at a time. `--jobs 1` reduces peak compiler memory.

The dependency build records the seven OpenMeshCraft inputs from the 2.9.2.65 checkout in `deps-patch-manifest.tsv`. Its install step checks both patches against the prepared source, verifies the wrapper and audits the arm64 platform of all three archives. It records their exact installed hashes, the public header and the CMake package in `.e0-openmeshcraft.json` inside the platform prefix. Configure, core build and export reject missing or changed installations. Export also binds the receipt and linked archives to `StudioLink.json`. Runtime validation rechecks the receipt before using the link contract.

For a copied 2.9.2.65 prefix without its receipt, keep the original CMake build, prepared source and install tree. The following command verifies the copy against all three before writing a new receipt. Use the matching platform and paths for each build. Older prefixes require a fresh dependency build.

```sh
python3 -B scripts/native_inputs.py --record-omc --platform macos \
  --prefix build/native/prefix-macos --omc-source build/native/p3c-profiles \
  --omc-build build/native/deps-macos/dep_OpenMeshCraft-29265-prefix/src/dep_OpenMeshCraft-build
```

`StudioHost` reads one JSON command per line. Initialize profile selection with `profiles` before opening and slicing a model. The app sends that command during startup.

```sh
build/native/core-macos/StudioSettingsSchemaTests \
  build/native/upstream/resources build/native/schema-test
python3 scripts/pin-native-settings-schema.py build/native/schema-test --check
python3 scripts/generate-desktop-settings-layout.py --check
```

To regenerate after an intentional settings update, run the pin and layout commands without `--check` and review the diffs. The schema pin records both the raw producer hash and the published build input hash. The HTTP example in the published schema uses the reserved example.invalid host. The layout generator checks the schema hash and the upstream source files that define it. The renderer still reads native settings from the running engine.

The release includes the settings illustrations. To regenerate them from the pinned upstream source, use `python3 scripts/generate-help-pictures.py` and `python3 scripts/generate-pattern-pictures.py`. The setting rows and explanations work without the illustrations.

Geometry-only files such as generic 3MF and STL carry no slicer settings. A program using `StudioHost` must submit its chosen printer, process and filament through the `profiles` command before `open` and `slice`. The iPad applies its selection during startup. Use a fresh workspace and keep the original file read-only when comparing output.

## iOS app

For a source-only checkout, build the pinned OpenSSL framework before resolving the Swift packages. Its source archive hash, build recipe and output hash manifest bind the generated framework. Build outputs remain local.

```sh
python3 scripts/build-printer-openssl.py --jobs 2
python3 scripts/native-build.py deps --platform simulator
python3 scripts/native-build.py core --platform simulator
python3 scripts/native-build.py export --platform simulator
python3 scripts/studio-runtime-link.py prepare --platform simulator \
  --output build/native/runtime-simulator
python3 scripts/native-build.py app --platform simulator --configuration Release \
  --overlay build/native/runtime-simulator/StudioRuntimeLink.xcconfig
```

Use `--configuration Debug` for the other app configuration. Add `--build-for-testing` to compile the offline test targets. For an unsigned physical-target compile use `--platform device` throughout and a separate runtime overlay. Both iOS platforms use the Release native engine. Simulator and device static archives are separate even though both use arm64.

The archive exporter checks the complete link closure, Mach-O platform metadata and matching SDK. Some dependency assembly members leave the SDK field unrecorded. The exporter collects proof from the same build’s verbose Boost and PNG assembly compiler logs and GMP configuration records. It binds the evidence to exact archive hashes and checks the selected SDK, deployment and architecture. Keep the original logs and configuration records with the outputs. If an unfamiliar archive has unrecorded SDK fields, use `--sdk-zero-provenance` with reviewed evidence from that build.

The generated Xcode project uses the checked-in Swift package resolution. The app build validates its exact runtime overlay and stages the pinned public resources on every build. A simulator build, simulator launch, device installation and printer operation are separate checks.

To verify the P3C resources in a built app, run `python3 scripts/release/check_project.py --app-bundle path/to/Studio.app` with the same two source checkouts available. The check reads committed files offline and compares the staged P3C manifest and resource hashes with those sources.

## Offline fixtures

The bundled sample and generic assembly are synthetic fixtures with recorded hashes. Local qualification can also use retained wire responses, owner-provided 3MFs and captured preview or camera inputs. These paths are injected through `STUDIO_TEST_*` environment variables. The two retained storage tests use the original internal routing fixtures when present and report a skip when those audit inputs are absent. Other fixture tests cover the portable storage and routing contracts. Keep owner artifacts and generated build evidence outside any source snapshot.

The original `scripts/core-build.py` and retained E0 graph continue to support historical qualification. Their paths and audit receipts are outside the source-only commands above.
