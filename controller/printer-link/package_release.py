"""Stage and sign an Apple silicon Companion release in a new directory."""
import argparse
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from controller.fresh_install import Runtime
from controller.release_version import mac_distribution_name
from controller.stage_fresh_companion import seal_runtime, stage

MACHO_HEADERS = {bytes.fromhex(value) for value in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
)}


def sign(path, identity, team, identifier=None):
    command = ["codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity]
    if identifier:
        command.extend(["--identifier", identifier])
    subprocess.run([*command, path], check=True)
    subprocess.run(["codesign", "--verify", "--strict", path], check=True)
    details = subprocess.run(["codesign", "-dvvv", path], capture_output=True, text=True, check=True).stderr
    required = ("Authority=Developer ID Application:", "Timestamp=", "runtime", "TeamIdentifier=" + team)
    if not all(value in details for value in required):
        raise ValueError("Expected a timestamped Developer ID Application signature for this team")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path, help="unsigned Release StudioPrinterLink.app")
    parser.add_argument("--python-payload", required=True, type=Path, help="relocatable CPython 3.13 arm64 root")
    parser.add_argument("--identity", required=True, help="Developer ID Application signing identity")
    parser.add_argument("--team", required=True, help="Developer Team ID")
    parser.add_argument("--output", required=True, type=Path, help="new inactive build directory")
    args = parser.parse_args()
    output = args.output.resolve()
    if "Applications" in output.parts:
        parser.error("Select an inactive build directory outside Applications")
    info = plistlib.loads((args.app / "Contents/Info.plist").read_bytes())
    try:
        filename = mac_distribution_name(info)
    except ValueError as error:
        parser.error(str(error))
    for module in ("fresh_update.py", "mac_update.py", "update_feed.py", "update_trust.py"):
        if not (ROOT / "controller" / module).is_file():
            parser.error(f"Missing automatic update module {module}")
    bundle_id = info["CFBundleIdentifier"]
    output.mkdir(mode=0o700, exist_ok=False)
    built = stage(args.app.resolve(), args.python_payload.resolve(), ROOT, output / "staged",
                  python_relative="bin/python3.13", team=args.team)
    original = Path(built["app"])
    app = original.with_name(filename)
    original.rename(app)
    notices = app / "Contents/Resources/Distribution"
    notices.mkdir()
    for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        shutil.copyfile(ROOT / name, notices / name)
    shutil.copyfile(Path(__file__).with_name("CORRESPONDING-SOURCE.md"), notices / "CORRESPONDING-SOURCE.md")
    shutil.copytree(ROOT / "licenses/packages", notices / "licenses/packages")
    for path in sorted((app / "Contents/Resources/FreshRuntime/python").rglob("*")):
        if path.is_file():
            with path.open("rb") as stream:
                header = stream.read(4)
            if header in MACHO_HEADERS:
                sign(path, args.identity, args.team)
    seal_runtime(app, team=args.team, builds_root=output)
    sign(app, args.identity, args.team, bundle_id)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    runtime = Runtime(app)
    result = json.loads(subprocess.check_output([runtime.helper, "--check-installation"]))
    if (not result["signature_valid"] or not result["ready_for_enrollment"]
            or any(result[key] for key in ("credentials_read", "network_created", "print_attempted", "authority_changed"))):
        raise ValueError("Offline installation diagnostic failed")
    archive = output / "notarization-input.zip"
    subprocess.run(["ditto", "-c", "-k", "--norsrc", "--keepParent", app, archive], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/release/check_binary_privacy.py", archive,
                    "--forbidden-prefix", str(ROOT), "--forbidden-prefix", str(output)], check=True)
    print(archive)


if __name__ == "__main__":
    main()
