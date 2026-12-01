"""Copy only reviewed public source/resources; never read config or credentials.

The printer-link helper compiles byte-for-byte copies of the iPad's shared
print command (StudioProjectFile.swift), MQTT codec, printer trust and X.509
policy, pairing transport (v2) and pairing v3 record layer and server, plus the
pinned vendor anchors. It also freezes a tree digest of the
PrinterFileTransfer package it links against.

--refresh explicitly copies the sources and rewrites the manifest.
--check requires exact current source, generated-copy and frozen-tree hashes.
Nothing is rewritten or adapted; there is no network access.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil

HERE = Path(__file__).resolve().parent
NATIVE = HERE.parents[1]
SOURCES = {
    **{f"Studio/Sources/{name}.swift": f"Sources/StudioPrinterLinkCore/Generated/{name}.swift"
       for name in ("StudioProjectFile", "StudioMQTTCodec", "StudioPrinterTrust", "StudioPrinterCertificatePolicy", "StudioPairingTransport",
                    "StudioPairingHandoff", "StudioPairingServerV3", "StudioPairingScanPayload")},
    "Packages/PrinterFileTransfer/Sources/CameraTrustPolicy/Resources/printer.cer": "Resources/printer.cer",
}
# Source tree the helper links (path dependency). Build products, local
# package state and evidence folders are excluded; the source, lockfile and
# the prebuilt OpenSSL xcframework are frozen.
FROZEN_TREES = {"Packages/PrinterFileTransfer": ("Package.swift", "Package.resolved", "Sources", "Binary")}
IGNORED_NAMES = frozenset({".DS_Store"})
# SwiftPM writes this package's own Package.resolved (its originHash covers
# the path dependency). Its pins must equal the reviewed lockfile's pins.
LOCKFILE = ("Package.resolved", "Packages/PrinterFileTransfer/Package.resolved")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def tree_entries(root, parts):
    entries = []
    for part in parts:
        top = root / part
        if top.is_symlink() or top.is_file():
            candidates = [top]
        elif top.is_dir():
            candidates = sorted(p for p in top.rglob("*") if p.is_symlink() or p.is_file())
        else:
            raise SystemExit("frozen_tree_missing")
        for path in candidates:
            if path.name in IGNORED_NAMES:
                continue
            relative = path.relative_to(root).as_posix()
            if path.is_symlink():
                value = "link:" + hashlib.sha256(str(path.readlink()).encode()).hexdigest()
            else:
                value = digest(path)
            entries.append((relative, value))
    return sorted(entries)


def tree_digest(root, parts):
    entries = tree_entries(root, parts)
    hashed = hashlib.sha256()
    for relative, value in entries:
        hashed.update(relative.encode() + b"\0" + value.encode() + b"\n")
    return hashed.hexdigest(), len(entries)


def pins_digest(path):
    pins = json.loads(path.read_bytes())["pins"]
    return hashlib.sha256(json.dumps(sorted(pins, key=lambda p: p["identity"]), sort_keys=True).encode()).hexdigest()


def build_manifest():
    files = [{"source": source, "copy": target, "sha256": digest(NATIVE / source)}
             for source, target in SOURCES.items()]
    trees = []
    for source, parts in FROZEN_TREES.items():
        tree_sha, count = tree_digest(NATIVE / source, parts)
        trees.append({"source": source, "include": list(parts), "file_count": count, "tree_sha256": tree_sha})
    local, reviewed = LOCKFILE
    lockfile = {"copy": local, "reviewed_source": reviewed, "pins_sha256": pins_digest(NATIVE / reviewed)}
    return {"schema_version": 1, "source_root": "../..", "files": files, "frozen_trees": trees, "lockfile": lockfile}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.refresh == args.check:
        parser.error("choose --refresh or --check")
    manifest = build_manifest()
    path = HERE / "source-manifest.json"
    if args.refresh:
        for item in manifest["files"]:
            target = HERE / item["copy"]
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(NATIVE / item["source"], target)
        path.write_text(json.dumps(manifest, indent=2) + "\n")
    else:
        recorded = json.loads(path.read_bytes())
        if recorded != manifest or any(digest(HERE / e["copy"]) != e["sha256"] for e in manifest["files"]):
            raise SystemExit("source_copy_mismatch")
        local = HERE / manifest["lockfile"]["copy"]
        if local.exists() and pins_digest(local) != manifest["lockfile"]["pins_sha256"]:
            raise SystemExit("lockfile_pins_mismatch")
    print(json.dumps({"verified_files": len(manifest["files"]), "frozen_trees": len(manifest["frozen_trees"]),
                      "network_attempted": False}))


if __name__ == "__main__":
    main()
