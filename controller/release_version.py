"""Source build metadata. Packaged runtimes use their sealed build identity."""
import argparse
from pathlib import Path
import plistlib
import re

VERSION_FILE = Path(__file__).resolve().parents[1] / "VERSION"


def release_version():
    value = VERSION_FILE.read_text(encoding="ascii")
    match = re.fullmatch(r"(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})-beta\n?", value)
    if match is None:
        raise ValueError("VERSION must contain one major.minor.patch-beta version")
    major, minor, patch = match.groups()
    short = f"{major}.{minor}.{patch}"
    display = f"v{major}.{minor}" if patch == "0" else f"v{short}"
    return short, f"{display} Beta"


def mac_companion_info(relay_host):
    if (len(relay_host) > 253 or not re.fullmatch(r"[a-z0-9-]+(?:\.[a-z0-9-]+)+", relay_host)
            or not re.search(r"[a-z]", relay_host.rsplit(".", 1)[1])):
        raise ValueError("STUDIO_RELAY_HOST must be a DNS host name")
    version, display = release_version()
    return {
        "CFBundleIdentifier": "org.polyform.Studio.ControllerPrinterLink",
        "CFBundleName": "Polyform Slicer Companion",
        "CFBundleDisplayName": "Polyform Slicer Companion",
        "CFBundleIconFile": "StudioCompanion",
        "CFBundleExecutable": "studio-printer-link",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": "29",
        "LSMinimumSystemVersion": "14.0",
        "StudioReleaseDisplayVersion": display,
        "StudioRelayHost": relay_host,
        "NSBonjourServices": ["_studio-pair._tcp"],
        "NSLocalNetworkUsageDescription": (
            "Polyform Slicer Companion pairs with your iPhone or iPad and connects to your printer over your local network."
        ),
    }


def validate_mac_release_info(info):
    """Check the exact public metadata before creating any signed output."""
    if not isinstance(info, dict):
        raise ValueError("Expected a Companion Info.plist dictionary")
    relay = info.get("StudioRelayHost")
    if not isinstance(relay, str) or info != mac_companion_info(relay):
        raise ValueError("Rebuild the Mac app with the current Companion metadata")
    if relay.endswith((".test", ".invalid", ".localhost", ".example")) or any(
        relay == domain or relay.endswith("." + domain)
        for domain in ("example.org", "example.com", "example.net")
    ):
        raise ValueError("A test relay cannot be packaged for distribution")


def mac_distribution_name(info):
    """Keep the installed path intact until the sealed updater commits."""
    validate_mac_release_info(info)
    return f"{info['CFBundleName']} {info['CFBundleVersion']}.app"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mac-info", metavar="RELAY_HOST", help="emit the Mac Info.plist")
    args = parser.parse_args()
    if args.mac_info is None:
        print(*release_version(), sep="\n")
    else:
        try:
            print(plistlib.dumps(mac_companion_info(args.mac_info), sort_keys=False).decode("ascii"), end="")
        except ValueError as error:
            parser.error(str(error))
