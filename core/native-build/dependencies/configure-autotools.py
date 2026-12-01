#!/usr/bin/env python3
"""Run target configure with a host build triplet and keep target tools separate."""
import argparse
import pathlib
import subprocess
import sys

parser = argparse.ArgumentParser()
parser.add_argument("--source", type=pathlib.Path, required=True)
parser.add_argument("--cross", required=True)
parser.add_argument("command", nargs=argparse.REMAINDER)
args = parser.parse_args()
command = args.command[1:] if args.command[0] == "--" else args.command
if args.cross.lower() in ("true", "on", "1"):
    guess = next((p for p in (args.source / "config.guess", args.source / "build-aux/config.guess") if p.exists()), None)
    if guess is None:
        parser.error(f"missing host config.guess in {args.source}")
    # GMP's wrapper expands its sibling script path without quoting it. Run
    # with a relative $0 so the preserved SSD path's spaces cannot split it.
    build = subprocess.check_output(["/bin/sh", "./" + str(guess.relative_to(args.source))], cwd=args.source, text=True).strip()
    command.append(f"--build={build}")
print("Running target configure; explicit build triplet:", build if args.cross.lower() in ("true", "on", "1") else "native", flush=True)
sys.exit(subprocess.call(command, cwd=args.source))
