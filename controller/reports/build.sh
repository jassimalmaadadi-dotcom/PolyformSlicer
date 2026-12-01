#!/bin/bash
set -euo pipefail
# Build/package only. Never launches a subscriber or reads any pairing data.
reports_root="$(cd "$(dirname "$0")" && pwd)"
PYTHONDONTWRITEBYTECODE=1 python3 "$reports_root/generate_sources.py" --check
swift build --package-path "$reports_root" --configuration debug --jobs 2 --force-resolved-versions --product studio-report-reader
reports_bin="$(swift build --package-path "$reports_root" --configuration debug --show-bin-path)"
reports_app="$reports_root/build/StudioReportReader.app"
mkdir -p "$reports_app/Contents/MacOS" "$reports_app/Contents/Resources/CoreResources/cert"
cp "$reports_bin/studio-report-reader" "$reports_app/Contents/MacOS/studio-report-reader"
cp "$reports_root/Resources/CoreResources/cert/printer.cer" "$reports_app/Contents/Resources/CoreResources/cert/printer.cer"
cat > "$reports_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.polyform.Studio.ControllerReports</string>
<key>CFBundleName</key><string>Studio Controller Reports</string>
<key>CFBundleExecutable</key><string>studio-report-reader</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>NSLocalNetworkUsageDescription</key><string>Read status from the printer you explicitly paired with this Mac controller.</string>
</dict></plist>
PLIST
codesign --force --sign - "$reports_app"
shasum -a 256 "$reports_app/Contents/MacOS/studio-report-reader" "$reports_root/source-manifest.json"
