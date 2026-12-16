#!/usr/bin/env python3
"""Pin the settings schema produced by a passing StudioSettingsSchemaTests run."""
import argparse
import hashlib
import json
from pathlib import Path
import re

from native_inputs import REPO, UPSTREAM_COMMIT, reviewed_stack, sha256, upstream_source, verify_upstream

PRODUCERS = (
    "PrintConfig.cpp", "PrintConfig.hpp", "Config.cpp", "Config.hpp", "Preset.cpp", "Preset.hpp"
)
SCHEMA = REPO / "core/generated/settings-schema.json"
DOC_EXAMPLE = re.compile(r"(https?://)[^/\s\",\\]+@[^/\s\",\\]+")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("result", type=Path, help="Directory written by StudioSettingsSchemaTests")
    parser.add_argument("--check", action="store_true", help="Check checked-in inputs without rewriting them")
    args = parser.parse_args()
    source = upstream_source()
    verify_upstream(source)
    report = json.loads((args.result / "settings-schema-tests.json").read_text())
    if report.get("success") is not True:
        raise SystemExit("Schema tests must pass before updating the pin.")
    original = (args.result / SCHEMA.name).read_bytes()
    raw = original.decode()
    # Preserve the producer's exact serialization. Replace the illustrative
    # URL with a reserved example host in public documentation only.
    text, examples = DOC_EXAMPLE.subn("https://example.invalid", raw)
    if examples != 1:
        raise SystemExit("Review changes in the schema's HTTP user-information example.")
    # The schema is emitted by the patched engine, while desktop layout inputs
    # are read from the pristine checkout. Bind both sets of producer hashes.
    _, overlays = reviewed_stack()
    source_hashes = {f"src/libslic3r/{name}": sha256(source / "src/libslic3r" / name) for name in PRODUCERS}
    producers = {}
    for path, digest in source_hashes.items():
        overlay = overlays.get(path)
        if overlay and overlay["before"] != digest:
            raise SystemExit("Settings producer baseline differs from the native manifest: " + path)
        producers[path] = overlay["sha256"] if overlay else digest
    metadata = {"source_commit": UPSTREAM_COMMIT,
                "settings_schema_sha256": hashlib.sha256(text.encode()).hexdigest(),
                "source_files_sha256": source_hashes,
                "producer_files_sha256": producers,
                "raw_schema_sha256": hashlib.sha256(original).hexdigest(),
                "documented_transform": "The HTTP documentation example uses the reserved example.invalid host."}
    pin = SCHEMA.with_suffix(".source.json")
    encoded = json.dumps(metadata, indent=2) + "\n"
    if args.check:
        if SCHEMA.read_text() != text or pin.read_text() != encoded:
            raise SystemExit("The pinned settings schema differs from the generated input.")
    else:
        SCHEMA.write_text(text)
        pin.write_text(encoded)
    print(f"Pinned schema with {len(json.loads(text)['definitions'])} definitions")


if __name__ == "__main__":
    main()
