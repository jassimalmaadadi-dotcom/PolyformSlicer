#!/bin/bash
set -euo pipefail
# Build/package only. Never launches the helper, reads a Keychain item or any
# pairing data, contacts a printer, signs or installs anything. Signing with
# the Apple Development identity (explicit --identifier
# org.polyform.Studio.ControllerPrinterLink), installation and pinning are
# separate, reviewed steps owned by the deploy lead.
link_root="$(cd "$(dirname "$0")" && pwd -P)"
jobs="${JOBS:-1}"
link_configuration="${STUDIO_PRINTER_LINK_CONFIGURATION:-debug}"
link_scratch="${STUDIO_PRINTER_LINK_SCRATCH:-$link_root/.build}"
link_app="${STUDIO_PRINTER_LINK_APP_OUTPUT:-$link_root/build/StudioPrinterLink.app}"
relay_host="${STUDIO_RELAY_HOST:?Set STUDIO_RELAY_HOST to the intended relay hostname}"
app_metadata="$(python3 -I -B "$link_root/../release_version.py" --mac-info "$relay_host")"
# Validate before compiling. Output must be new, canonical and independent of
# SwiftPM's reusable scratch directory. Never resolve a caller's alias silently.
python3 -I -B - "$link_scratch" "$link_app" "$jobs" "$link_configuration" <<'PATHS'
from pathlib import Path
import sys
scratch, app = map(Path, sys.argv[1:3])
for path in (scratch, app):
    if not path.is_absolute() or path.resolve(strict=False) != path:
        raise SystemExit('Build paths must be canonical absolute paths outside existing application bundles')
if scratch.exists() and not scratch.is_dir():
    raise SystemExit('Scratch must be a directory')
if app.name != 'StudioPrinterLink.app' or app.exists() or app.is_symlink():
    raise SystemExit('App output must be a new StudioPrinterLink.app; preserve the existing output')
if scratch == app or scratch.is_relative_to(app) or app.is_relative_to(scratch):
    raise SystemExit('App output and scratch must be independent directories')
if any(parent.suffix == '.app' for parent in (*scratch.parents, *app.parents)):
    raise SystemExit('Do not build inside an existing application bundle')
if sys.argv[4] not in ('debug', 'release'):
    raise SystemExit('STUDIO_PRINTER_LINK_CONFIGURATION must be debug or release')
if sys.argv[3] not in ('1', '2'):
    raise SystemExit('JOBS must be 1 or 2 on this build host')
PATHS
PYTHONDONTWRITEBYTECODE=1 python3 -I -B "$link_root/generate_sources.py" --check
mkdir -p "$link_scratch"
# Keep source diagnostics portable, including in transitive package code.
# The Release executable carries neither DWARF nor linker debug-map paths.
source_root="$(cd "$link_root/../.." && pwd -P)"
build_flags=()
for mapping in "$link_scratch=/build" "$source_root=/source"; do
    build_flags+=(-Xswiftc -file-prefix-map -Xswiftc "$mapping"
                  -Xswiftc -debug-prefix-map -Xswiftc "$mapping"
                  -Xcc "-ffile-prefix-map=$mapping"
                  -Xcxx "-ffile-prefix-map=$mapping")
done
if [ "$link_configuration" = release ]; then
    build_flags+=(-Xswiftc -gnone -Xlinker -S)
fi
swift build --package-path "$link_root" --scratch-path "$link_scratch" --configuration "$link_configuration" --jobs "$jobs" --skip-update --force-resolved-versions --product studio-printer-link "${build_flags[@]}"
link_bin="$(swift build --package-path "$link_root" --scratch-path "$link_scratch" --configuration "$link_configuration" --show-bin-path)"
# mkdir without -p claims this exact fresh app. A competing creator cannot be
# overwritten after the earlier validation; incomplete packages stay as evidence.
mkdir -p "$(dirname "$link_app")"
mkdir "$link_app"
mkdir -p "$link_app/Contents/MacOS" "$link_app/Contents/Resources/CoreResources/cert"
cp "$link_bin/studio-printer-link" "$link_app/Contents/MacOS/studio-printer-link"
# SwiftBuild may add a developer-toolchain Swift runtime path even though
# the packaged executable uses the macOS runtime. Edit only the fresh unsigned
# copy, before runtime staging and outer signing.
if [ "$link_configuration" = release ]; then
    python3 -I -B - "$link_app/Contents/MacOS/studio-printer-link" <<'RUNPATHS'
from pathlib import Path
import re
import subprocess
import sys

executable = sys.argv[1]
swiftc = Path(subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip())
toolchain_lib = swiftc.resolve().parents[1] / "lib"

def runpaths():
    details = subprocess.check_output(["/usr/bin/otool", "-l", executable], text=True)
    return re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+) \(offset \d+\)", details)

for entry in runpaths():
    path = Path(entry).resolve()
    if path.is_relative_to(toolchain_lib):
        relative = path.relative_to(toolchain_lib).parts
        if len(relative) == 2 and relative[1] == "macosx" and re.fullmatch(r"swift(?:-[0-9.]+)?", relative[0]):
            subprocess.run(["xcrun", "install_name_tool", "-delete_rpath", entry, executable], check=True)
if set(runpaths()) - {"/usr/lib/swift", "@loader_path"}:
    raise SystemExit("Unexpected Release executable runtime search path")
RUNPATHS
fi
# MQTT trust (StudioPrinterTrust: Bundle.main CoreResources/cert/printer.cer).
cp "$link_root/Resources/printer.cer" "$link_app/Contents/Resources/CoreResources/cert/printer.cer"
# FTPS trust (PrinterFileTransfer's CameraTrustPolicy resource bundle, found
# through Bundle.main.resourceURL). The helper refuses to start without it.
cp -R "$link_bin/PrinterFileTransfer_CameraTrustPolicy.bundle" "$link_app/Contents/Resources/"
# The native SwiftPM backend emits this resource-only bundle flat. Normalize
# only the fresh copied output to the standard macOS bundle layout; no duplicate
# anchor, source-bundle mutation or inspector/signature exception is needed.
python3 -I -B - "$link_app/Contents/Resources/PrinterFileTransfer_CameraTrustPolicy.bundle" <<'TRUST_LAYOUT'
from pathlib import Path
import hashlib
import plistlib
import sys
bundle = Path(sys.argv[1])
if bundle.is_symlink() or not bundle.is_dir():
    raise SystemExit('Trust bundle must be a copied directory')
flat = bundle / 'printer.cer'
if flat.exists() or flat.is_symlink():
    if flat.is_symlink() or not flat.is_file() or set(bundle.iterdir()) != {flat}:
        raise SystemExit('Unexpected flat trust-bundle contents')
    if hashlib.sha256(flat.read_bytes()).hexdigest() != '36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0':
        raise SystemExit('Vendor anchors differ')
    resources = bundle / 'Contents' / 'Resources'
    resources.mkdir(parents=True)
    flat.rename(resources / 'printer.cer')
    (bundle / 'Contents' / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'printerfiletransfer.CameraTrustPolicy.resources',
        'CFBundleName': 'PrinterFileTransfer_CameraTrustPolicy',
        'CFBundlePackageType': 'BNDL'}, sort_keys=False))
TRUST_LAYOUT
printf '%s\n' "$app_metadata" > "$link_app/Contents/Info.plist"
# Reuse Studio's existing app identity without regenerating artwork. The ic10
# ICNS element is the unmodified 1024px PNG. Optional context metadata is only
# an explicit absolute path, never file contents or an exported credential.
python3 -I -B - "$link_root/../../Studio/Resources/Assets.xcassets" "$link_app" "${STUDIO_PRINTER_LINK_SETUP_CONTEXT:-}" <<'IDENTITY'
from pathlib import Path
import os
import plistlib
import struct
import sys
assets, app = Path(sys.argv[1]), Path(sys.argv[2])
png = (assets / "AppIcon.appiconset/StudioIcon.png").read_bytes()
if (png[:8] != b'\x89PNG\r\n\x1a\n' or png[12:16] != b'IHDR' or
        len(png) > 8 * 1024 * 1024 or struct.unpack('>II', png[16:24]) != (1024, 1024)):
    raise SystemExit('Expected the existing 1024px Studio app icon')
resources = app / 'Contents' / 'Resources'
(resources / 'StudioCompanion.png').write_bytes(png)
element = b'ic10' + struct.pack('>I', len(png) + 8) + png
(resources / 'StudioCompanion.icns').write_bytes(b'icns' + struct.pack('>I', len(element) + 8) + element)
# Setup artwork is copied separately, leaving the application icon bytes intact.
marks = assets / "PolyformPrinterMark.imageset"
for filename, appearance in (("Mark.png", "Light"), ("Mark-Dark.png", "Dark")):
    mark = (marks / filename).read_bytes()
    if (len(mark) < 33 or mark[:8] != b'\x89PNG\r\n\x1a\n' or mark[12:16] != b'IHDR' or
            not all(0 < dimension <= 2048 for dimension in struct.unpack('>II', mark[16:24])) or
            (appearance == "Dark" and mark[25] not in (4, 6))):
        raise SystemExit(f"Expected the approved {appearance.lower()} setup mark")
    (resources / f"StudioCompanionMark{appearance}.png").write_bytes(mark)
if sys.argv[3]:
    path = sys.argv[3]
    if not path.startswith('/') or os.path.normpath(path) != path or '\x00' in path or len(path.encode()) > 4096:
        raise SystemExit('Setup context must be an explicit absolute normalized path')
    info = app / 'Contents' / 'Info.plist'
    metadata = plistlib.loads(info.read_bytes())
    metadata['StudioSetupContextPath'] = path
    info.write_bytes(plistlib.dumps(metadata, sort_keys=False))
IDENTITY
plutil -lint "$link_app/Contents/Info.plist" >/dev/null
for pinned in "$link_app/Contents/Resources/CoreResources/cert/printer.cer" \
              "$link_app/Contents/Resources/PrinterFileTransfer_CameraTrustPolicy.bundle/Contents/Resources/printer.cer"; do
    [ "$(shasum -a 256 "$pinned" | cut -d' ' -f1)" = "36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0" ] || {
        echo "vendor anchors differ: $pinned" >&2; exit 1; }
done
echo "unsigned: sign, verify (codesign --verify --deep --strict) and install separately"
shasum -a 256 "$link_app/Contents/MacOS/studio-printer-link" "$link_root/source-manifest.json"
