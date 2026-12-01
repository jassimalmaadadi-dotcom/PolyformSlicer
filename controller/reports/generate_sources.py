"""Copy only reviewed public source/resources; never read config or credentials.

--refresh explicitly refreshes the manifest; --check requires exact current
source and generated-copy hashes. No rewriting/adapting the trust policy.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil

HERE = Path(__file__).resolve().parent
NATIVE = HERE.parents[1]
SOURCES = {
    **{f"Studio/Sources/{name}.swift": f"Sources/StudioReportCore/Generated/{name}.swift"
       for name in ("StudioMQTTCodec", "StudioPrinterTrust", "StudioPrinterCertificatePolicy")},
    "Packages/PrinterFileTransfer/Sources/CameraTrustPolicy/Resources/printer.cer": "Resources/CoreResources/cert/printer.cer",
    **{f"Studio/Tests/TrustFixtures/{name}.der": f"Tests/StudioReportCoreTests/Fixtures/{name}.der"
       for name in ("root", "other", "legacy-ten-year", "san-mismatch", "tampered-signature", "weak-leaf", "client-only")}
}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.refresh == args.check:
        parser.error("choose --refresh or --check")
    shared = json.loads((NATIVE / "Packages/PrinterFileTransfer/Package.resolved").read_bytes())["pins"]
    local = json.loads((HERE / "Package.resolved").read_bytes())["pins"]
    if shared != local:
        raise SystemExit("lockfile_pins_mismatch")
    entries = [{"source": source, "copy": target, "sha256": digest(NATIVE / source)}
               for source, target in SOURCES.items()]
    manifest = {"schema_version": 1, "source_root": "../..", "files": entries}
    path = HERE / "source-manifest.json"
    if args.refresh:
        for item in entries:
            target = HERE / item["copy"]
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(NATIVE / item["source"], target)
        path.write_text(json.dumps(manifest, indent=2) + "\n")
    elif json.loads(path.read_bytes()) != manifest or any(digest(HERE / e["copy"]) != e["sha256"] for e in entries):
        raise SystemExit("source_copy_mismatch")
    print(json.dumps({"verified_files": len(entries), "network_attempted": False}))


if __name__ == "__main__":
    main()
