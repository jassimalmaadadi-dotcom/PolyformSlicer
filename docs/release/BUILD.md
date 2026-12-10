# Build and test

Use a **fresh checkout or extracted source candidate**. Run commands from its root unless indicated. Caches may accelerate a build, but a release verification must record whether it actually used a fresh dependency build, previously compiled libraries or an existing signing identity.

## Tools

The Apple/native path needs an Apple silicon Mac, Xcode with the required iOS SDK and simulator runtime, Swift 6.2 or newer, XcodeGen, CMake, Ninja, Git, Python 3.12 (used for verification) and the native dependencies’ configure tools. Install Autoconf, Automake, Libtool and pkg-config for the source recipes that use them. The app’s deployment minimum is iOS/iPadOS 26. A Windows desktop build targets Windows 11 x64. Node is used for the relay tests.

## Native slicer and Apple app

~~~sh
python3 scripts/native-build.py fetch
python3 scripts/build-printer-openssl.py --jobs 1
python3 scripts/native-build.py deps --platform macos --jobs 1
python3 scripts/native-build.py core --platform macos --target StudioHost --jobs 1
python3 scripts/check.py --native
~~~

`fetch` prepares the pinned Bambu engine source, native dependency recipes and P3C profile checkout in `build/native`. `STUDIO_UPSTREAM_SOURCE` can point at an existing clean checkout of the exact engine commit. If the engine is already prepared, run `python3 scripts/native-build.py fetch-profiles` to fetch just the pinned P3C profile checkout. The build applies the project patches to its build copy. Keep debug, release, simulator and device outputs distinct. Allow substantial disk space for multiple native graphs.

For the iPad and iPhone, build the dependency graph again for the target platform. The archive export validates platform and architecture before linking the app.

~~~sh
python3 scripts/native-build.py deps --platform simulator --jobs 1
python3 scripts/native-build.py core --platform simulator --jobs 1
python3 scripts/native-build.py export --platform simulator
python3 scripts/studio-runtime-link.py prepare --platform simulator --output build/runtime/simulator-beta
python3 scripts/native-build.py app --platform simulator --configuration Release --overlay build/runtime/simulator-beta/StudioRuntimeLink.xcconfig
~~~

Use `--configuration Debug` for a debug app and `--platform device` for the device graph. The exporter checks assembly objects whose SDK field is zero against compiler and SDK evidence from that specific build. If that evidence is missing, inspect its verbose compiler logs and follow the diagnostic. A separately reviewed proof can be supplied through `--sdk-zero-provenance`.

Set `STUDIO_SIM_OVERLAY` to the generated xcconfig before running `scripts/check.py --app --simulator "…"` with an installed simulator name. App builds stage profiles offline. For a direct Xcode build or app check that uses a custom native build directory, set `STUDIO_P3C_PROFILE_SOURCE` to that directory's `p3c-profiles` checkout. Test the shared Apple build on both an iPad and an iPhone.

## Desktop Companions

**Mac.** Use the package in `controller/printer-link`. Its source verifier checks the canonical shared files, lockfile and trust anchors. For an offline developer build use an isolated folder and `STUDIO_RELAY_HOST=relay.example.test`. The example domain is for tests. The product operator supplies the real relay host for distribution. Building the app wrapper, staging the bundled runtime, signing nested code and the outer app, and verifying installation readiness are separate steps. A development signature can qualify a local copy. A public installer needs its own suitable signature and notarization. [Mac build and staging guide](../../controller/printer-link/README.md)

**Windows.** Follow the pinned LLVM-MinGW, CPython, OpenSSL and wheel inputs in the Windows guide. The packager verifies the pinned wheel filenames and hashes. Test the portable ZIP before building the per-user installer from that same payload. On Windows, run the packaged executable’s `--self-test` and inspect the result before pairing a real printer. [Windows build guide](../../controller/windows/README.md) · [Installer build and verification](../../controller/windows/INSTALLER.md)

## Relay and offline tests

Use an isolated Python environment. The optional direct-link implementation uses QUIC. The complete transport suite needs the QUIC dependency even when the release is configured for a relay-only deployment.

~~~sh
python3 -m venv .venv
.venv/bin/python -m pip install -r controller/requirements-offline-test.txt
npm ci --prefix controller/cloudflare --ignore-scripts --no-audit --no-fund
mkdir -p build/qa/relay-state
STUDIO_COMPANION_PYTHON="$PWD/.venv/bin/python" \
STUDIO_MINIFLARE_NODE_MODULES="$PWD/controller/cloudflare/node_modules" \
STUDIO_E2E_STATE_ROOT="$PWD/build/qa/relay-state" \
  .venv/bin/python -B scripts/check.py
~~~

Checks write a separate run directory beneath `build/qa`. Set `STUDIO_CHECK_ROOT` to use a different local disk. The quick check covers controller, server, relay, scripts and release tools. Platform-specific tests and tests requiring optional tools can be skipped by their own suites; inspect the counts. No quick check deploys a worker or sends commands to hardware.

For operator configuration, start with the reviewed example Worker configuration, supply the intended public DNS hostname at build time, and use the deployment platform’s secret store. Never commit a populated operator configuration. End users pair with the Companion and do not provision cloud infrastructure.

## Troubleshooting

- **Wrong engine revision or missing schema.** Confirm the engine commit, run the public bootstrap and regenerate its matching resources. Keep other engine versions in separate build directories.
- **Missing TLS framework or incompatible archive.** Build the pinned OpenSSL input and the native graph for the exact simulator/device architecture. Read the archive validation error before attempting another link.
- **Mac setup refuses to run.** Check the bundle identity and nested signatures. Use the installation diagnostic from the Mac guide before investigating network discovery.
- **Printer or camera unavailable.** Check the current printer model, firmware, local network permission, matching printer profile and the pairing status of both endpoints. Do not repeat an uncertain print.
- **Files picker stalls.** Save the copy on this iPad and inspect the Exports folder in Files. Keep the original project when reporting a file-provider failure.
