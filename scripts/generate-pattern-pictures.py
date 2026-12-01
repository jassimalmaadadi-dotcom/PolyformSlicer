#!/usr/bin/env python3
"""Turn Bambu Studio's dropdown pictures into app images.

The desktop draws a small picture beside a dropdown choice whenever
resources/images/param_<choice value>.svg exists (Field.cpp). This script takes
those pictures for every choice value in the app's settings schema, renders
each with macOS's own SVG support, and writes one image set per choice under
Studio/Resources/Assets.xcassets/Patterns: the desktop's drawing for light
appearance and the same drawing with inverted tones for dark. Run it again
after the pinned Bambu Studio source or the settings schema changes.
"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

from native_inputs import REPO as NATIVE, upstream_source, verify_upstream

IMAGES = upstream_source() / "resources/images"
DEFAULT_SCHEMA = NATIVE / "core/generated/settings-schema.json"
DEFAULT_OUTPUT = NATIVE / "Studio/Resources/Assets.xcassets/Patterns"
PIXELS = 128  # 64 pt at the iPad's 2x

RENDER = r'''
import AppKit
let arguments = CommandLine.arguments
let pixels = Int(arguments[1])!, output = URL(fileURLWithPath: arguments[2])
for path in arguments.dropFirst(3) {
    let source = URL(fileURLWithPath: path)
    let name = String(source.deletingPathExtension().lastPathComponent.dropFirst("param_".count))
    guard let image = NSImage(contentsOf: source), image.isValid else { fputs("cannot read \(path)\n", stderr); exit(1) }
    func bitmap() -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
    let light = bitmap(), dark = bitmap()
    // Same drawing, inverted tones. The data is premultiplied, so a channel c with alpha a becomes a - c.
    let data = dark.bitmapData!
    for offset in stride(from: 0, to: dark.bytesPerRow * pixels, by: 4) {
        let alpha = data[offset + 3]
        for channel in 0..<3 { data[offset + channel] = alpha &- min(alpha, data[offset + channel]) }
    }
    try! light.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name + ".png"))
    try! dark.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name + "-dark.png"))
}
'''


def choice_values(schema):
    definitions = json.loads(schema.read_text(encoding="utf-8"))["definitions"]
    return {choice["value"] if isinstance(choice, dict) else choice
            for definition in definitions for choice in definition.get("enum_choices", [])}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--schema", type=Path, default=DEFAULT_SCHEMA)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    options = parser.parse_args()
    verify_upstream(upstream_source())
    values = choice_values(options.schema)
    sources = sorted(path for path in IMAGES.glob("param_*.svg") if path.stem[len("param_"):] in values)
    if len(sources) < 20:
        raise SystemExit(f"only {len(sources)} dropdown pictures matched the schema; expected about 30")
    with tempfile.TemporaryDirectory(prefix="studio-patterns-") as scratch:
        scratch = Path(scratch)
        (scratch / "render.swift").write_text(RENDER, encoding="utf-8")
        rendered = scratch / "png"
        rendered.mkdir()
        subprocess.run(["swift", str(scratch / "render.swift"), str(PIXELS), str(rendered), *map(str, sources)], check=True)
        if options.output.exists():
            shutil.rmtree(options.output)
        options.output.mkdir(parents=True)
        (options.output / "Contents.json").write_text(json.dumps(
            {"info": {"author": "xcode", "version": 1}, "properties": {"provides-namespace": True}}, indent=2) + "\n")
        for source in sources:
            name = source.stem[len("param_"):]
            folder = options.output / f"{name}.imageset"
            folder.mkdir()
            for suffix in ("", "-dark"):
                shutil.copyfile(rendered / f"{name}{suffix}.png", folder / f"{name}{suffix}.png")
            (folder / "Contents.json").write_text(json.dumps({
                "images": [
                    {"idiom": "universal", "filename": f"{name}.png", "scale": "2x"},
                    {"idiom": "universal", "filename": f"{name}-dark.png", "scale": "2x",
                     "appearances": [{"appearance": "luminosity", "value": "dark"}]},
                ],
                "info": {"author": "xcode", "version": 1},
            }, indent=2) + "\n")
    print(f"{len(sources)} pictures -> {options.output}")


if __name__ == "__main__":
    main()
