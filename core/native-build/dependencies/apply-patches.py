#!/usr/bin/env python3
"""Apply each pinned patch once, rejecting a mismatched extracted source tree."""
import argparse
from pathlib import Path
import subprocess
import sys

parser = argparse.ArgumentParser()
parser.add_argument("--source", type=Path, required=True)
parser.add_argument("patches", type=Path, nargs="+")
args = parser.parse_args()
for patch in args.patches:
    common = ["git", "-C", str(args.source), "apply", "--ignore-space-change", "--whitespace=fix"]
    if subprocess.run(common + ["--check", str(patch)], capture_output=True).returncode == 0:
        result = subprocess.run(common + ["--verbose", str(patch)])
        if result.returncode:
            sys.exit(result.returncode)
    elif subprocess.run(common + ["--reverse", "--check", str(patch)], capture_output=True).returncode == 0:
        print(f"Already applied: {patch.name}", flush=True)
    else:
        parser.error(f"patch does not match pinned extracted source: {patch}")
