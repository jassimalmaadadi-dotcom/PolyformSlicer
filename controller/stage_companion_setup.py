"""Inactive copy/finalize helpers; never sign, install, launch or change a service.

stage-app copies one explicit candidate to a fresh private output and embeds
only the future context path. Signing/sealing is a separate reviewed step.
finalize creates the context after that final app has been sealed in a selected
managed manifest. No credentials are embedded in the application bundle.
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat

try:
    from . import prepare_setup_context as setup
except ImportError:
    import prepare_setup_context as setup


def selected_app(path):
    path = setup.exact_path(path)
    if (not path.is_dir() or path.suffix != ".app" or path.stat().st_uid != os.getuid() or
            path.stat().st_mode & 0o022):
        setup.reject("invalid_selected_app")
    total = 0
    for folder, dirs, files in os.walk(path, followlinks=False):
        for name in dirs + files:
            entry = Path(folder) / name
            info = entry.lstat()
            if (info.st_uid != os.getuid() or info.st_mode & 0o022 or
                    not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode))):
                setup.reject("unqualified_app_entry")
            if stat.S_ISREG(info.st_mode):
                total += info.st_size
                if total > 384 * 1024 * 1024:
                    setup.reject("app_size_limit")
    info_path = path / "Contents" / "Info.plist"
    metadata = plistlib.loads(setup.read_file(info_path, 65536, private=False))
    if (metadata.get("CFBundleIdentifier") != "org.polyform.Studio.ControllerPrinterLink" or
            metadata.get("CFBundleExecutable") != "studio-printer-link"):
        setup.reject("wrong_selected_app")
    return path, metadata


def planned_context(value):
    value = str(value)
    path = Path(value)
    if (not path.is_absolute() or os.path.normpath(value) != value or "\x00" in value or
            len(value.encode()) > 4096 or path.name != "Studio Companion Setup.json" or
            path.parent.exists() or path.parent.is_symlink() or
            path.parent.parent.resolve(strict=True) != path.parent.parent):
        setup.reject("fresh_context_directory_required")
    return path


def stage_app(source, output, context):
    source, metadata = selected_app(source)
    context = planned_context(context)
    output = Path(output)
    if (not output.is_absolute() or output.exists() or output.is_symlink() or
            os.path.normpath(str(output)) != str(output) or output.parent.resolve(strict=True) != output.parent):
        setup.reject("fresh_output_required")
    if (output.is_relative_to(source) or source.is_relative_to(output) or
            context.is_relative_to(output) or context.is_relative_to(source)):
        setup.reject("independent_paths_required")
    output.mkdir(mode=0o700)
    target = output / "StudioPrinterLink.app"
    shutil.copytree(source, target, symlinks=True)
    metadata["StudioSetupContextPath"] = str(context)
    # A managed owner update must never offer fresh provisioning when its
    # descriptor is not ready. Only this new copy changes; keep the source.
    metadata["StudioFreshSetupAvailable"] = False
    # This intentionally invalidates a copied signature. The original is never
    # edited; the destination must be signed/verified by the packaging owner.
    (target / "Contents" / "Info.plist").write_bytes(plistlib.dumps(metadata, sort_keys=False))
    receipt = {"staged": True, "app": str(target), "context": str(context),
               "requires_signing": True, "context_prepared": False, "activated": False}
    fd = os.open(output / "setup-staging.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as stream:
        json.dump(receipt, stream, sort_keys=True); stream.write("\n")
    return receipt


def finalize(app, manifest, remote):
    app, metadata = selected_app(app)
    context = planned_context(metadata.get("StudioSetupContextPath", ""))
    # The exact executable path must already be part of the final managed seal.
    # prepare() revalidates all selected config/file/remote identities and hashes.
    policy = setup.object_from(setup.read_file(manifest))
    worker = setup.object_from(setup.read_file(policy["worker_config"], 65536))
    if worker.get("lan_print", {}).get("executable") != str(app / "Contents" / "MacOS" / "studio-printer-link"):
        setup.reject("final_app_not_managed")
    result = setup.prepare(manifest, remote, context.parent)
    if result != context:
        setup.reject("context_path_mismatch")
    return {"prepared": True, "context": str(result), "activated": False,
            "signing_verified": False, "credentials_exported": False}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    stage = sub.add_parser("stage-app")
    stage.add_argument("--app", type=Path, required=True)
    stage.add_argument("--output", type=Path, required=True)
    stage.add_argument("--context", type=Path, required=True)
    finish = sub.add_parser("finalize")
    finish.add_argument("--app", type=Path, required=True)
    finish.add_argument("--manifest", type=Path, required=True)
    finish.add_argument("--remote-pairing", type=Path, required=True)
    args = parser.parse_args()
    try:
        result = (stage_app(args.app, args.output, args.context) if args.action == "stage-app" else
                  finalize(args.app, args.manifest, args.remote_pairing))
        print(json.dumps(result, sort_keys=True))
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        raise SystemExit("companion_setup_staging_failed") from None
