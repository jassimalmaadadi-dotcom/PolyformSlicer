#!/usr/bin/env python3
"""Report SwiftUI code that bypasses the calm design system (aesthetic fix 16).

Read-only. Scans Studio/Sources/*.swift and lists, per rule, every line that
uses a raw value or a stock style where a design token or component exists:

  secondary        .secondary / .tertiary styles   -> StudioColor.textSecondary / textTertiary
  corner-radius    raw cornerRadius numbers        -> StudioRadius.*
  padding          raw numeric .padding(...)       -> StudioSpace.* / StudioCanvasInsets.*
  segmented        .pickerStyle(.segmented)        -> StudioSegmented
  menu-picker      .pickerStyle(.menu)             -> StudioMenuValue / StudioMenuValueRow
  palette          StudioPalette.*                 -> StudioColor.*
  system-colour    Color.orange/.red/.green/...    -> StudioColor.warning / danger / success
  mono-font        monospacedSystemFont            -> monospacedDigitSystemFont, StudioFont.value

By default it only reports and exits 0. With --strict it exits 1 when anything
is found. A line ending in `// lint-design: ignore` is skipped. The token
definitions (StudioDesignSystem.swift, StudioTheme.swift) are exempt.

    scripts/lint-design.py                 # summary per rule and file
    scripts/lint-design.py --details       # every finding with its line
    scripts/lint-design.py --rule padding  # one rule only
    scripts/lint-design.py --strict        # fail on any finding (CI)
"""
import argparse
import collections
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Studio" / "Sources"
EXEMPT = {"StudioDesignSystem.swift", "StudioTheme.swift"}
IGNORE = "lint-design: ignore"

NUMBER = r"-?\d+(?:\.\d+)?"
RULES = {
    "secondary": (
        re.compile(r"(?:foregroundStyle|foregroundColor|tint|fill|stroke)\(\s*(?:Color)?\.(?:secondary|tertiary|quaternary)\b"
                   r"|\bColor\.(?:secondary|tertiary)\b|HierarchicalShapeStyle\.secondary"),
        "use StudioColor.textSecondary / textTertiary",
    ),
    "corner-radius": (
        re.compile(r"cornerRadius:\s*" + NUMBER + r"\b|\.cornerRadius\(\s*" + NUMBER + r"\s*\)"),
        "use StudioRadius.panel / tile / field / swatch or Capsule()",
    ),
    "padding": (
        re.compile(r"\.padding\(\s*(?:\.[a-zA-Z]+\s*,\s*|\[[^\]]*\]\s*,\s*)?" + NUMBER + r"\s*\)"),
        "use StudioSpace (4/8/12/16/20/24/32) or StudioCanvasInsets",
    ),
    "segmented": (
        re.compile(r"\.pickerStyle\(\s*(?:\.segmented|SegmentedPickerStyle\(\))"),
        "use StudioSegmented",
    ),
    "menu-picker": (
        re.compile(r"\.pickerStyle\(\s*(?:\.menu|MenuPickerStyle\(\))"),
        "use StudioMenuValue / StudioMenuValueRow",
    ),
    "palette": (
        re.compile(r"\bStudioPalette\.[a-zA-Z]+"),
        "use the StudioColor token it aliases (see StudioTheme.swift)",
    ),
    "system-colour": (
        re.compile(r"(?<![\w.])(?:Color)?\.(?:orange|red|green|blue|yellow)\b(?!\s*[:=])"
                   r"|UIColor\.system(?:Orange|Red|Green|Blue)\b"),
        "use StudioColor.warning / danger / success / accentFill",
    ),
    "mono-font": (
        re.compile(r"monospacedSystemFont\(|\.monospaced\(\)|design:\s*\.monospaced"),
        "numbers use SF Pro tabular digits: StudioFont.value or monospacedDigitSystemFont",
    ),
}


def strip_comment(line):
    """Drop a trailing // comment that is outside a string literal."""
    in_string = False
    i = 0
    while i < len(line) - 1:
        c = line[i]
        if c == "\\":
            i += 2
            continue
        if c == '"':
            in_string = not in_string
        elif not in_string and line.startswith("//", i):
            return line[:i]
        i += 1
    return line


def scan(paths, rules):
    findings = []
    for path in paths:
        if path.name in EXEMPT:
            continue
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if IGNORE in line or line.lstrip().startswith("//"):
                continue
            code = strip_comment(line)
            for name in rules:
                if RULES[name][0].search(code):
                    findings.append((name, path, number, line.strip()))
    return findings


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--strict", action="store_true", help="exit 1 when anything is found")
    parser.add_argument("--details", action="store_true", help="print every finding")
    parser.add_argument("--rule", action="append", choices=sorted(RULES), help="limit to a rule (repeatable)")
    parser.add_argument("files", nargs="*", type=Path, help="Swift files (default: Studio/Sources/*.swift)")
    args = parser.parse_args()

    paths = [p.resolve() for p in args.files] if args.files else sorted(SOURCES.glob("*.swift"))
    rules = args.rule or list(RULES)
    findings = scan(paths, rules)

    by_rule = collections.Counter(name for name, *_ in findings)
    by_file = collections.defaultdict(collections.Counter)
    for name, path, _, _ in findings:
        by_file[path.name][name] += 1

    if args.details:
        for name, path, number, text in findings:
            print(f"{path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}:{number}: [{name}] {text}")
        print()

    print("Design lint (calm design system)")
    for name in rules:
        print(f"  {name:<14} {by_rule[name]:>5}   {RULES[name][1]}")
    print(f"  {'total':<14} {len(findings):>5}")
    if findings and not args.details:
        print("\nBy file:")
        for name, counts in sorted(by_file.items(), key=lambda item: -sum(item[1].values())):
            parts = ", ".join(f"{rule} {count}" for rule, count in counts.most_common())
            print(f"  {name}: {parts}")
        print("\nRun with --details for every line.")
    return 1 if args.strict and findings else 0


if __name__ == "__main__":
    sys.exit(main())
