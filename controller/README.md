# Polyform Slicer Companion v0.1 Beta

The Mac and Windows packages use the release label derived from the root
`VERSION` file. The Mac bundle uses an independent build number. The
controller API, pairing protocol and persisted data schema have independent
compatibility versions stored in each package’s sealed build identity.

## Offline tests

Run from the repository root using a Python 3.12 or newer environment with
the versions in `requirements-offline-test.txt` and Node.js 22.23.1. The
Windows TLS-chain integration test requires Python 3.13. The pairing tests
can use a locally built production C pairing wrapper via `STUDIO_TEST_PAKE`.
The [Windows package self-test](windows/README.md) runs it with the embedded
runtime on Windows.

```sh
python3 -B -m unittest discover -s controller/tests -q
python3 -B -m unittest discover -s controller/server/tests -q
python3 -B -m unittest discover -s controller/windows/tests -q
(cd controller/cloudflare && node --test worker*.test.mjs)
```

These use synthetic inputs, local subprocesses and loopback connections. The
relay pilot also runs entirely offline with
`node controller/cloudflare/pilot-100-offline.mjs`.

## Mac package

Use macOS with Xcode providing Swift 6.2 or newer and the exact SwiftPM pins
in `printer-link/Package.resolved`. The [Swift helper build](printer-link/README.md)
checks generated Swift copies, certificates, lock pins and the retained
PrinterFileTransfer tree before compiling. Resolve those pinned inputs before
building offline. For an optimized app, set
`STUDIO_PRINTER_LINK_CONFIGURATION=release`.

The tested runtime starts with the [CPython 3.13.18 macOS arm64
install-only archive](https://github.com/astral-sh/python-build-standalone/releases/tag/20261124)
`cpython-3.13.18+20261124-aarch64-apple-darwin-install_only.tar.gz`.
Its SHA-256 is `ae7030747b3daddea6925f4e270918c5d977f0347fe5d03adae94ce3a630ed74`.
Extract the verified tarball into a temporary folder. From its `python`
directory, copy `bin/python3.13` and the `lib` tree into a new payload with
the same layout. Exclude existing site-packages, bytecode caches, the
`pkgconfig`, `test`, `idlelib` and `ensurepip` directories, and the
`config-*` directories and static Python libraries. For the headless
Companion runtime, also omit the duplicate `libpython3.13.dylib`, which the
standalone executable links statically. Omit Tcl/Tk libraries and data
directories, `tkinter` and its `_tkinter` extension. The stage step checks
that the runtime imports its own dependencies. Retain notices included
with the copied files. Obtain the exact wheels in
`requirements-macos-runtime.txt` from PyPI, then install offline into the new
payload. Use an independent CPython 3.13 interpreter with pip.

```sh
python3.13 -m pip install --no-index --no-deps --no-compile --require-hashes \
  --find-links /absolute/path/to/verified-wheels \
  --target /absolute/path/to/relocatable-python/lib/python3.13/site-packages \
  -r controller/requirements-macos-runtime.txt
python3 -B -m controller.stage_fresh_companion \
  --app /absolute/path/to/StudioPrinterLink.app \
  --python-payload /absolute/path/to/relocatable-python \
  --python-relative bin/python3.13 --native "$PWD" \
  --output /absolute/path/to/new-staging-directory --team YOURTEAMID
```

The release operator supplies the relay hostname at build time with
`STUDIO_RELAY_HOST`. The example hostname `relay.example.test` is reserved for
offline builds. The packaging flow admits a real Apple signature before
enrollment. Inspect the archived app using its
`Contents/MacOS/studio-printer-link --check-installation` command. This check
inspects bundle identity and trust resources without contacting a printer or
relay. Sign nested runtime code before sealing its file manifest with
`controller.stage_fresh_companion.seal_runtime`, then sign and verify the
outer app. An Apple Development-signed copy is for private qualification.
A publicly distributed app requires approved redistribution terms,
Developer ID Application signing and notarization.

## Windows and relay

Use the [Windows build recipe](windows/README.md) and
[installer recipe](windows/INSTALLER.md). Review the installer’s file payload
against the portable ZIP and run the bundled self-test on Windows 11 x64.
A signing or installation gate applies to the final copy served to users.

The relay’s neutral [configuration template](cloudflare/wrangler.example.jsonc)
provides the Durable Object binding and leaves request observability and
public preview URLs disabled. The release operator provisions approved
deployment settings and secrets. Companion users connect to the configured
service when pairing.
