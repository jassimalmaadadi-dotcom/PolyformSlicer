"""Stage the app privacy declaration before signing and verify a built bundle."""
from pathlib import Path
import argparse
import os
import plistlib

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "Studio/Resources/PrivacyInfo.xcprivacy"
TYPE = "NSPrivacyCollectedDataType"
PURPOSE = TYPE + "Purposes"
ANALYTICS = TYPE + "PurposeAnalytics"


def declaration(mode, platform, configuration):
    if mode not in ("", "disabled", "production"):
        raise ValueError("Unrecognized usage sharing mode")
    data = plistlib.loads(SOURCE.read_bytes())
    rows = data[TYPE + "s"]
    if data["NSPrivacyTracking"] or data["NSPrivacyTrackingDomains"] or any(
            row[TYPE + "Tracking"] or ANALYTICS in row[PURPOSE] for row in rows):
        raise ValueError("Review the baseline privacy declarations before packaging")
    if mode == "production":
        if (platform, configuration) != ("iphoneos", "Release"):
            raise ValueError("Usage sharing is restricted to device Release archives")
        for suffix in ("DeviceID", "OtherUsageData"):
            row, = [row for row in rows if row[TYPE] == TYPE + suffix]
            if row[TYPE + "Linked"] is not True:
                raise ValueError("Review linked data disclosures")
            row[PURPOSE].append(ANALYTICS)
        for suffix in ("ProductInteraction", "OtherDiagnosticData"):
            rows.append({TYPE: TYPE + suffix, TYPE + "Linked": True,
                         TYPE + "Tracking": False, PURPOSE: [ANALYTICS]})
    return data


def stage(output, mode, platform, configuration):
    if output.name != SOURCE.name or output.is_symlink() or output.resolve() == SOURCE:
        raise ValueError("Expected a separate app manifest output")
    contents = plistlib.dumps(declaration(mode, platform, configuration), sort_keys=False)
    output.parent.mkdir(parents=True, exist_ok=True)
    if not output.exists() or output.read_bytes() != contents:
        output.write_bytes(contents)


def verify(app, expected=""):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    mode = info["StudioUsageSharingMode"]
    if (mode or "disabled") != (expected or "disabled"):
        raise ValueError("The app sharing mode differs from the requested release")
    actual = plistlib.loads((app / SOURCE.name).read_bytes())
    if actual != declaration(mode, info.get("DTPlatformName"), "Release"):
        raise ValueError("The app privacy manifest does not match the packaged sharing mode")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-app", type=Path)
    args = parser.parse_args()
    mode = os.environ.get("STUDIO_USAGE_SHARING_MODE", "")
    if args.check_app:
        verify(args.check_app, mode)
    else:
        target = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["UNLOCALIZED_RESOURCES_FOLDER_PATH"]
        stage(target / SOURCE.name, mode, os.environ["PLATFORM_NAME"], os.environ["CONFIGURATION"])
