#!/usr/bin/env python3
"""Compare exported native slicing artifacts against the actual desktop oracle.

Each input directory contains report.json, effective-config.json, preview.json
and slice.gcode copied from one completed DocumentSession slice. No simulated
or repaired artifacts and no broad G-code normalization are accepted.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path


def read(path):
    return json.loads(path.read_text())


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("desktop", type=Path)
    p.add_argument("candidate", type=Path)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    if args.output.exists():
        raise RuntimeError("Comparison output already exists")
    a, b = args.desktop, args.candidate
    result = {"schema_version": 1, "success": False, "desktop": str(a),
              "candidate": str(b), "checks": [], "limitations": [
                  "Artifact parity is not physical printer qualification",
                  "Preview is display-sampled; byte-exact G-code comparison covers the complete exported path"]}

    def check(name, condition):
        result["checks"].append({"name": name, "passed": bool(condition)})

    try:
        ra, rb = read(a / "report.json"), read(b / "report.json")
        check("both slices completed", ra.get("success") and rb.get("success"))
        check("full effective configuration", read(a / "effective-config.json") == read(b / "effective-config.json"))
        keys = ("model_layer_count", "support_layer_count", "move_count", "extrusion_tools",
                "extrusion_role_move_counts", "extrusion_tool_role_move_counts", "filament_change_count",
                "preview_segments", "preview_source_segments", "model_volumes_per_extruder", "support_volumes_per_extruder")
        for key in keys:
            check(key, key in ra and key in rb and ra[key] == rb[key])
        check("estimated time within 0.01 seconds", math.isclose(ra["estimated_seconds"], rb["estimated_seconds"], rel_tol=0, abs_tol=0.01))
        ga, gb = sha(a / "slice.gcode"), sha(b / "slice.gcode")
        result["gcode_sha256"] = {"desktop": ga, "candidate": gb}
        check("byte-exact full G-code", ga == gb)
        pa, pb = read(a / "preview.json"), read(b / "preview.json")
        # Document revision is local history and deliberately not an oracle key.
        pa.pop("revision", None)
        pb.pop("revision", None)
        check("all processed display segments and layer data", pa == pb)
        result["success"] = all(c["passed"] for c in result["checks"])
    except Exception as error:
        result["error"] = str(error)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps({"success": result["success"], "report": str(args.output),
                      "failed": [c["name"] for c in result["checks"] if not c["passed"]]}))
    return 0 if result["success"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
