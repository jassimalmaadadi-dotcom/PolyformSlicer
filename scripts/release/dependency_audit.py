#!/usr/bin/env python3
"""Check the public revision/registry coordinates recorded in the release inventory."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[2]


def public_json(url, data=None):
    request = urllib.request.Request(url, data=None if data is None else json.dumps(data).encode(),
                                     headers={"Content-Type": "application/json",
                                              "User-Agent": "PolyformSlicer-dependency-review"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def resolve_tag(url, tag):
    if not re.fullmatch(r"https://github\.com/[\w.-]+/[\w.-]+\.git", url):
        raise ValueError("expected public GitHub Git origin")
    if re.fullmatch("[a-f0-9]{40}", tag):
        return tag
    if not re.fullmatch(r"[\w.-]+", tag):
        raise ValueError("invalid tag")
    ref = "refs/tags/" + tag
    result = subprocess.run(["git", "ls-remote", "--exit-code", url, ref, ref + "^{}"],
                            capture_output=True, text=True, timeout=35, check=True)
    refs = {name: oid for oid, name in (line.split() for line in result.stdout.splitlines())}
    return refs.get(ref + "^{}") or refs[ref]


def coordinates(inventory):
    records = []
    for dep in inventory["python_runtime_packages"]:
        records.append((dep["name"], dep["version"], "PyPI", None))
    for dep in inventory["swift_packages"]:
        records.append((dep["name"], dep["version"], "Git", {"commit": dep["revision"]}))
    engine = inventory["engine"]
    records.append((engine["name"], engine["release"], "Git", {"commit": engine["revision"]}))
    for dep in inventory["native_components"]:
        git = dep.get("upstream_git")
        records.append((dep["name"], dep["version"], "Git" if git else "unmapped", git))
    for dep in inventory["openssl"]:
        records.append(("OpenSSL (" + dep["platform"] + ")", dep["version"], "Git",
                        {"url": "https://github.com/openssl/openssl.git", "ref": "openssl-" + dep["version"]}))
    for dep in inventory.get("runtimes", []):
        records.append((dep["name"], dep["version"], "Git", dep["upstream_git"]))
    return records


def inspect_coordinate(item):
    name, ver, ecosystem, git = item
    row = {"name": name, "version": ver, "ecosystem": ecosystem}
    try:
        if ecosystem == "PyPI":
            package = urllib.parse.quote(name, safe="")
            registry = public_json("https://pypi.org/pypi/" + package + "/json")
            files = registry.get("releases", {}).get(ver, [])
            row.update(latest=registry["info"]["version"], pinned_release_exists=bool(files),
                       pinned_release_fully_yanked=bool(files) and all(f.get("yanked") for f in files))
            row["query"] = {"package": {"name": name, "ecosystem": ecosystem}, "version": ver}
        elif ecosystem == "Git":
            commit = git.get("commit") or resolve_tag(git["url"], git["ref"])
            if not re.fullmatch("[a-f0-9]{40}", commit):
                raise ValueError("invalid public revision")
            row["query"] = {"commit": commit}
        else:
            row["coverage"] = "manual review of embedded source or unmatched upstream"
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        row["coverage"] = "coordinate lookup failed: " + type(error).__name__
    return row


def run(inventory):
    with ThreadPoolExecutor(max_workers=4) as pool:
        rows = list(pool.map(inspect_coordinate, coordinates(inventory)))
    queried = [row for row in rows if "query" in row]
    try:
        response = public_json("https://api.osv.dev/v1/querybatch", {"queries": [r["query"] for r in queried]})
        results = response["results"]
        if len(results) != len(queried):
            raise ValueError("incomplete response")
        for row, result in zip(queried, results):
            row["advisories"] = sorted({v["id"] for v in result.get("vulns", [])})
            row["coverage"] = "OSV queried"
    except (OSError, ValueError, KeyError) as error:
        for row in queried:
            row["coverage"] = "advisory lookup failed: " + type(error).__name__
    return {"as_of": datetime.now(timezone.utc).isoformat(), "components": rows}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", type=Path, default=ROOT / "docs/release/dependencies.json")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    report = run(json.loads(args.inventory.read_text()))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("x") as f:
        json.dump(report, f, indent=2); f.write("\n")
    rows = report["components"]
    with_advisories = sum(bool(r.get("advisories")) for r in rows)
    uncovered = sum(r.get("coverage") != "OSV queried" for r in rows)
    missing = sum(r.get("pinned_release_exists") is False or r.get("pinned_release_fully_yanked", False) for r in rows)
    print(f"{len(rows)} components, {with_advisories} with advisories, {uncovered} need manual review, {missing} unavailable or yanked")
    return 1 if with_advisories or uncovered or missing else 0


if __name__ == "__main__":
    raise SystemExit(main())
