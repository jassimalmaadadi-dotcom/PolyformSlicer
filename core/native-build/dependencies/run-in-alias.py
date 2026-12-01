#!/usr/bin/env python3
"""Recreate E0's task-scoped path aliases; all actual data remains on the SSD."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

parser = argparse.ArgumentParser()
parser.add_argument("--alias-root", type=Path, required=True)
parser.add_argument("--source", type=Path, required=True)
parser.add_argument("--prefix", type=Path, required=True)
parser.add_argument("--name", required=True)
parser.add_argument("--manifest", type=Path, required=True)
parser.add_argument("--openssl-config", type=Path)
parser.add_argument("--prepare", action="store_true")
parser.add_argument("command", nargs=argparse.REMAINDER)
args = parser.parse_args()
root = args.alias_root
if root.parent != Path("/private/tmp") or not root.name.startswith("e0-deps-"):
    parser.error("alias root must be task-scoped /private/tmp/e0-deps-...")
if root.is_symlink() or (root.exists() and not root.is_dir()):
    parser.error("refusing to replace an existing non-directory alias root")
root.mkdir(exist_ok=True)
aliases = {root / args.name: args.source.absolute(), root / "prefix": args.prefix.absolute()}
if args.openssl_config:
    aliases[root / "openssl-ios.conf"] = args.openssl_config.absolute()
for alias, target in aliases.items():
    if os.path.lexists(alias):
        if not alias.is_symlink() or Path(os.readlink(alias)) != target:
            parser.error(f"refusing existing unrelated alias: {alias}")
    else:
        alias.symlink_to(target, target_is_directory=target.is_dir())
    entry = f"{alias}\t{target}\n"
    existing = args.manifest.read_text() if args.manifest.exists() else "alias\tcanonical_destination\n"
    if entry not in existing:
        args.manifest.write_text(existing + entry)
if args.prepare:
    sys.exit(0)
command = args.command[1:] if args.command and args.command[0] == "--" else args.command
if not command:
    parser.error("missing command")
alias_source = str(root / args.name)
command = [c.replace(str(args.source) + "/configure", alias_source + "/configure")
           .replace(str(args.source) + "/Configure", alias_source + "/Configure") for c in command]
environment = os.environ.copy()
environment["PWD"] = alias_source
# A prior interrupted GMP libtool link can leave usable .a files without the
# .lai metadata required by install. Recreate metadata via normal relinking;
# do not erase compiled objects or mutate arithmetic sources.
if args.name == "GMP" and command[-1] == "install":
    libraries = args.source / ".libs"
    if (libraries / "libgmpxx.a").exists() and not (libraries / "libgmpxx.lai").exists():
        print("Repairing interrupted GMP libtool install metadata by relinking", flush=True)
        repair = subprocess.run(["/usr/bin/make", "-j1", "MAKE=/usr/bin/make", "-W", "assert.lo",
                                 "libgmp.la", "libgmpxx.la"], cwd=alias_source, env=environment)
        if repair.returncode:
            sys.exit(repair.returncode)
sys.exit(subprocess.call(command, cwd=alias_source, env=environment))
