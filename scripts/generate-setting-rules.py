#!/usr/bin/env python3
"""Transcribe Bambu Studio's rules for dependent print settings from the pinned source.

The desktop decides which process settings are shown or enabled in
ConfigManipulation::toggle_print_fff_options (for example: the ironing options
appear only when an ironing type is chosen). That function is plain
configuration logic plus three look-ups through the desktop application object.
This script copies its body for the pinned commit, adapts those look-ups and the two toggle calls,
adds the backported embedded seam option to the perimeter rule, and writes core/generated/SettingRules.inc, which
core/SettingRules.hpp compiles. It fails loudly when the source no longer has
the expected shape, so the rules cannot drift from the desktop unnoticed.
"""
import argparse
import hashlib
from pathlib import Path
import re

from native_inputs import REPO, upstream_source, verify_upstream
NATIVE = REPO  # this work copy (native, or a worktree beside it)
SOURCE = upstream_source() / "src/slic3r/GUI/ConfigManipulation.cpp"
DEFAULT_OUTPUT = NATIVE / "core/generated/SettingRules.inc"
PIN = "56a57d00a591360cf41bf21383915ee5bf357be5"
SIGNATURE = "void ConfigManipulation::toggle_print_fff_options(DynamicPrintConfig *config, int variant_index, const bool is_global_config)"
STRING = re.compile(r'"(?:\\.|[^"\\])*"')

# Exact desktop text -> adapter text. Each must occur the stated number of times.
REPLACEMENTS = [
    # BambuStudio 847cd831, same wall-loop dependency as the seam position.
    ('"seam_position","seam_placement_away_from_overhangs","seam_gap"',
     '"seam_position","seam_placement_away_from_overhangs","seam_embedded_headroom","seam_gap"', 1),
    (SIGNATURE,
     "static void studio_toggle_print_fff_options(Slic3r::DynamicPrintConfig *config, int variant_index, const bool is_global_config, StudioSettingRuleRecorder &studio_rules)", 1),
    # 2.9.1 no longer reads the printer model here. It reads two printer facts from the edited printer
    # preset; the adapter's config is the full one, so they are read (and guarded) like every other input.
    ('wxGetApp().preset_bundle->printers.get_edited_preset().config.opt_bool("handle_hotend_as_extruder")',
     'config->opt_bool("handle_hotend_as_extruder")', 1),
    ("        const auto &printer_config = wxGetApp().preset_bundle->printers.get_edited_preset().config;\n", "", 1),
    ('printer_config.opt_bool("handle_hotend_as_extruder")', 'config->opt_bool("handle_hotend_as_extruder")', 1),
    ('printer_config.option<ConfigOptionFloatsNullable>("nozzle_diameter")', 'config->option<ConfigOptionFloatsNullable>("nozzle_diameter")', 1),
    ("    PresetBundle *preset_bundle = wxGetApp().preset_bundle;\n", "", 1),
    ('preset_bundle->printers.get_edited_preset().config.option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor")->value',
     'config->option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor")->value', 1),
    ("    std::string printer_type = wxGetApp().preset_bundle->printers.get_edited_preset().get_printer_type(wxGetApp().preset_bundle);\n", "", 1),
    ("DevPrinterConfigUtil::support_wrapping_detection(printer_type)", "studio_rules.wrapping_detection_supported", 1),
    # A member the desktop's settings tab sets for Bambu Lab printers.
    ("if (is_BBL_Printer)", "if (studio_rules.is_bbl_printer)", 1),
]
FORBIDDEN = ("wxGetApp", "preset_bundle", "DevPrinterConfigUtil", "MessageDialog", "_L(", "m_msg_dlg_parent", "cb_toggle", "is_BBL_Printer")


def function_text(source):
    start = source.find(SIGNATURE)
    if start < 0 or source.find(SIGNATURE, start + 1) >= 0:
        raise SystemExit("toggle_print_fff_options was not found exactly once in the pinned source")
    i, depth, opened = source.index("{", start), 0, False
    while i < len(source):
        literal = STRING.match(source, i)
        if literal:
            i = literal.end(); continue
        if source.startswith("//", i):
            i = source.index("\n", i); continue
        if source.startswith("/*", i):
            i = source.index("*/", i) + 2; continue
        if source[i] == "{":
            depth += 1; opened = True
        elif source[i] == "}":
            depth -= 1
            if opened and depth == 0:
                return source[start:i + 1]
        i += 1
    raise SystemExit("unbalanced braces in toggle_print_fff_options")


def transcribe():
    source = SOURCE.read_text(encoding="utf-8")
    body = function_text(source)
    for old, new, count in REPLACEMENTS:
        if body.count(old) != count:
            raise SystemExit(f"expected {count} occurrence(s) of: {old[:70]}…, found {body.count(old)}")
        body = body.replace(old, new)
    body, fields = re.subn(r"\btoggle_field\(", "studio_rules.field(", body)
    body, lines = re.subn(r"\btoggle_line\(", "studio_rules.line(", body)
    if fields < 30 or lines < 60:
        raise SystemExit(f"unexpectedly few rules: {fields} field toggles, {lines} line toggles")
    for word in FORBIDDEN:
        if word in body:
            raise SystemExit(f"the function now depends on the desktop application ({word}); review before transcribing")
    # Every setting the rules read without checking that it exists. The adapter
    # refuses to evaluate when one is missing instead of dereferencing nothing.
    inputs = sorted(set(re.findall(r'config->(?:opt_\w+|option)(?:<[^()]*>)?\(\s*"([A-Za-z0-9_]+)"', body)))
    if len(inputs) < 40:
        raise SystemExit(f"unexpectedly few rule inputs: {len(inputs)}")
    header = (
        "// GENERATED by scripts/generate-setting-rules.py. Do not edit.\n"
        "// Bambu Studio's ConfigManipulation::toggle_print_fff_options, copied from the pinned source\n"
        f"// (commit {PIN}, file sha256 {hashlib.sha256(SOURCE.read_bytes()).hexdigest()}).\n"
        "// Adapted application look-ups and toggle calls. Embedded seam perimeter dependency from 847cd831.\n"
        f"// {fields} field toggles and {lines} line toggles.\n\n")
    listed = "static const char *const studio_setting_rule_inputs[] = {\n" + "".join(f'    "{key}",\n' for key in inputs) + "};\n\n"
    return header + listed + body + "\n", fields, lines


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--check", action="store_true", help="fail when the output file is out of date; write nothing")
    options = parser.parse_args()
    verify_upstream(upstream_source())
    text, fields, lines = transcribe()
    if options.check:
        if not options.output.is_file() or options.output.read_text(encoding="utf-8") != text:
            raise SystemExit(f"{options.output} is out of date; run scripts/generate-setting-rules.py")
        print(f"up to date: {fields} field toggles, {lines} line toggles")
        return
    options.output.parent.mkdir(parents=True, exist_ok=True)
    options.output.write_text(text, encoding="utf-8")
    print(f"{fields} field toggles, {lines} line toggles -> {options.output}")


if __name__ == "__main__":
    main()
