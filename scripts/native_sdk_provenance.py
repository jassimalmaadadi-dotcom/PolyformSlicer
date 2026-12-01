"""Bind known SDK-unrecorded assembly members to their build evidence."""
import json
from pathlib import Path
import re
import shlex

from native_inputs import UPSTREAM_COMMIT, sha256

ASSEMBLY_TARGETS = {"libboost_context.a": "Boost", "libpng16.a": "PNG"}


def evidence_line(path, text, arguments):
    return {"evidence_path": str(path), "evidence_sha256": sha256(path),
            "command_text": text, "arguments": arguments}


def compiler_flags(arguments):
    relevant = []
    for index, arg in enumerate(arguments):
        if arg in ("-arch", "-isysroot", "--sysroot", "-target", "--target", "--sdk"):
            relevant.extend(arguments[index:index + 2])
        elif arg.startswith(("-miphoneos-version-min=", "-mios-simulator-version-min=", "--target=", "--sysroot=")):
            relevant.append(arg)
    return relevant


def assembly_evidence(dependency_build, target, members):
    directory = dependency_build / f"dep_{target}-prefix/src/dep_{target}-stamp"
    matched = {}
    for path in sorted(directory.glob(f"dep_{target}-build-*.log")):
        for text in path.read_text().splitlines():
            if "-c " not in text or ".S" not in text:
                continue
            arguments = shlex.split(text)
            for index, arg in enumerate(arguments[:-1]):
                if arg != "-o" or Path(arguments[index + 1]).name not in members:
                    continue
                member = Path(arguments[index + 1]).name
                if any(Path(a).name + ".o" == member for a in arguments if a.endswith(".S")):
                    matched[member] = evidence_line(path, text, compiler_flags(arguments))
    if not all(member in matched for member in members):
        raise ValueError(f"Missing compiler commands for SDK-unrecorded {target} assembly")
    return [matched[member] for member in members]


def gmp_evidence(dependency_build, sdk):
    root = dependency_build / "dep_GMP-prefix"
    makefile = root / "src/dep_GMP/Makefile"
    command_file = root / "tmp/dep_GMP-cfgcmd.txt"
    lines = makefile.read_text().splitlines()
    commands = []
    for name in ("CC", "CFLAGS"):
        text = next((line for line in lines if line.startswith(name + " = ")), None)
        if text is None:
            raise ValueError(f"Missing GMP {name} compiler configuration")
        commands.append(evidence_line(makefile, text, compiler_flags(shlex.split(text))))
    for text in command_file.read_text().splitlines():
        match = re.search(r"SDKROOT=([^;\"']+)", text)
        if match and Path(match[1].strip()).resolve() == sdk.resolve():
            commands.append(evidence_line(command_file, text, ["SDKROOT=" + match[1].strip()]))
            break
    else:
        raise ValueError("Missing selected SDK in the GMP configuration command")
    return commands


def collect(dependency_build, audited, prefix, sdk, platform, deployment):
    """Collect exact compiler evidence for the known upstream assembly archives."""
    dependency_build = dependency_build.resolve(strict=True)
    archives = []
    for archive in audited:
        members = archive["sdk_unrecorded_members"]
        if not members:
            continue
        path = Path(archive["path"])
        if path.name == "libgmp.a":
            commands = gmp_evidence(dependency_build, sdk)
        elif path.name in ASSEMBLY_TARGETS:
            commands = assembly_evidence(dependency_build, ASSEMBLY_TARGETS[path.name], members)
        else:
            raise ValueError(f"Review the SDK-unrecorded members in {path.name}")
        archives.append({"path": str(path), "sha256": archive["sha256"], "sdk_zero_member_count": len(members),
                         "commands": commands})
    if not archives:
        return None
    proof = {"schema_version": 1, "evidence_kind": "reviewed_compiler_commands_for_sdk_unrecorded_members",
             "source_commit": UPSTREAM_COMMIT, "platform": platform, "deployment": ".".join(map(str, deployment[:2])),
             "prefix": str(prefix), "sdk_path": str(sdk), "sdk_settings_sha256": sha256(sdk / "SDKSettings.json"),
             "archives": archives}
    path = dependency_build.parent / f"studio-{platform}-sdk-zero-provenance.json"
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(proof, indent=2) + "\n")
    temporary.replace(path)
    return path
