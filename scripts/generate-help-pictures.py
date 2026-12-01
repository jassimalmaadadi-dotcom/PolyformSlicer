#!/usr/bin/env python3
"""Turn Bambu Studio's setting illustrations into app images.

The desktop's explanation card (ParamTooltip) shows a drawing for some settings,
stored as resources/tooltip/images/<name>.png with a <name>_dark.png partner.
This script takes every drawing named in Studio/Resources/SettingHelp.json,
scales it to the card's width and writes one image set per drawing under
Studio/Resources/Assets.xcassets/Help, light and dark. Run it again after
scripts/generate-setting-help.py changes that file.
"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

from native_inputs import REPO as NATIVE, upstream_source, verify_upstream

IMAGES = upstream_source() / "resources/tooltip/images"
HELP = NATIVE / "Studio/Resources/SettingHelp.json"
DEFAULT_OUTPUT = NATIVE / "Studio/Resources/Assets.xcassets/Help"
WIDTH = 640  # 320 pt at the iPad's 2x: the explanation card's picture width


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    options = parser.parse_args()
    verify_upstream(upstream_source())
    settings = json.loads(HELP.read_text(encoding="utf-8"))["settings"]
    names = sorted({entry["picture"] for entry in settings.values() if "picture" in entry})
    if len(names) < 30:
        raise SystemExit(f"only {len(names)} drawings are named in SettingHelp.json; expected about 39")
    with tempfile.TemporaryDirectory(prefix="studio-help-") as scratch:
        scratch = Path(scratch)
        if options.output.exists():
            shutil.rmtree(options.output)
        options.output.mkdir(parents=True)
        (options.output / "Contents.json").write_text(json.dumps(
            {"info": {"author": "xcode", "version": 1}, "properties": {"provides-namespace": True}}, indent=2) + "\n")
        for name in names:
            light, dark = IMAGES / f"{name}.png", IMAGES / f"{name}_dark.png"
            if not light.is_file():
                raise SystemExit(f"missing drawing {light.name}")
            folder = options.output / f"{name}.imageset"
            folder.mkdir()
            images = []
            for source, suffix, appearance in ((light, "", None), (dark, "-dark", "dark")):
                if not source.is_file():
                    continue
                target = folder / f"{name}{suffix}.png"
                staged = scratch / target.name
                shutil.copyfile(source, staged)
                subprocess.run(["sips", "--resampleWidth", str(WIDTH), str(staged)], check=True, capture_output=True)
                shutil.copyfile(staged, target)
                entry = {"idiom": "universal", "filename": target.name, "scale": "2x"}
                if appearance:
                    entry["appearances"] = [{"appearance": "luminosity", "value": appearance}]
                images.append(entry)
            (folder / "Contents.json").write_text(json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")
    print(f"{len(names)} drawings -> {options.output}")


if __name__ == "__main__":
    main()
