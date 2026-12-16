#!/usr/bin/env python3
"""Extract the pinned Bambu FFF settings layout without building or running it.

This deliberately bounded parser understands the active Tab.cpp builders, option
variables, shared lines, literal axis loops, and the three explicitly expanded
helpers. It is not a C++ interpreter. Runtime visibility/dependency predicates are
recorded as unevaluated; no generated placement claims they have been ported.
Every schema key has an explicit desktop placement or Additional settings fallback.
"""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import re

from native_inputs import REPO, UPSTREAM_COMMIT, reviewed_stack, upstream_source, verify_upstream

SOURCE = upstream_source()
TAB = SOURCE / "src/slic3r/GUI/Tab.cpp"
CONFIG = SOURCE / "src/libslic3r/PrintConfig.cpp"
DEFAULT_SCHEMA = REPO / "core/generated/settings-schema.json"
DEFAULT_OUTPUT = REPO / "Studio/Resources/DesktopSettingsLayout.json"
PIN = UPSTREAM_COMMIT
# The engine patch adds just these two options. Preserve all base Tab.cpp
# positions and cite the desktop revision and lines for the inserted rows.
BACKPORT_REVISION = "7aff212e8ab491fb29065973e65de5e5fe0918b8"
BACKPORT_ROWS = {
    "process.quality.seam_placement_away_from_overhangs": ("seam_embedded_headroom", 3125),
    "process.strength.bottom_color_penetration_layers": ("cross_part_color_penetration", 3211),
}
STRING = r'"(?:\\.|[^"\\])*"'
TOKEN = re.compile(STRING + r"|'(?:\\.|[^'\\])*'|//[^\n]*|/\*[\s\S]*?\*/")


def blank(text):
    return re.sub(r"[^\n]", " ", text)


def clean_source(text):
    """Preserve line numbers and remove comments/inactive constant #if branches."""
    text = TOKEN.sub(lambda m: blank(m[0]) if m[0].startswith(("//", "/*")) else m[0], text)
    stack, output = [], []
    for line in text.splitlines(keepends=True):
        directive = re.match(r"\s*#(if|ifdef|ifndef|else|elif|endif)\b(.*)", line)
        if directive:
            kind, value = directive[1], directive[2].strip()
            if kind == "if":
                stack.append(value != "0" if value in ("0", "1") else None)
            elif kind in ("ifdef", "ifndef"):
                stack.append(None)
            elif kind == "else":
                if stack[-1] is not None:
                    stack[-1] = not stack[-1]
            elif kind == "elif":
                stack[-1] = None
            else:
                stack.pop()
            output.append(blank(line))
        else:
            output.append(blank(line) if False in stack else line)
    if stack:
        raise ValueError("Unbalanced preprocessor conditions")
    return "".join(output)


def matching(text, start, opening="(", closing=")"):
    assert text[start] == opening
    depth, index = 1, start + 1
    while index < len(text):
        if text[index] in "\"'":
            quote = text[index]
            index += 1
            while index < len(text) and text[index] != quote:
                index += 2 if text[index] == "\\" else 1
        elif text[index] == opening:
            depth += 1
        elif text[index] == closing:
            depth -= 1
            if not depth:
                return index
        index += 1
    raise ValueError("Unbalanced C++ expression")


def split_args(text):
    result, start, index = [], 0, 0
    while index < len(text):
        if text[index] in "({[":
            index = matching(text, index, text[index], {"(": ")", "{": "}", "[": "]"}[text[index]])
        elif text[index] == '"':
            match = re.match(STRING, text[index:])
            index += len(match[0]) - 1
        elif text[index] == ",":
            result.append(text[start:index].strip())
            start = index + 1
        index += 1
    result.append(text[start:].strip())
    return result


def literal(expression):
    expression = expression.strip()
    # Translation wrappers and adjacent C++ string literals preserve English source labels.
    if re.fullmatch(r'(?:L|_L|_)\([\s\S]*\)', expression):
        expression = expression[expression.index("(") + 1:-1].strip()
    found = list(re.finditer(STRING, expression))
    if found and re.sub(STRING, "", expression).strip() in ("", "L"):
        return "".join(json.loads(m[0]) for m in found)
    return None


def slug(value):
    return re.sub(r"[^a-z0-9]+", "-", value.lower()).strip("-") or "untitled"


class Extractor:
    def __init__(self, schema):
        self.raw = TAB.read_text()
        self.source = clean_source(self.raw)
        self.schema = {d["key"]: d for d in schema["definitions"]}
        if schema["version"] != 2 or len(self.schema) != len(schema["definitions"]):
            raise ValueError("A unique-key schema v2 export is required")
        self.pages, self.unresolved, self.method_ranges = [], [], {}
        self.page = self.group = None
        self.scope = ""
        self.row_ids = set()

    def method(self, name):
        match = re.search(r"\b" + re.escape(name) + r"\s*\([^;]*?\)\s*\{", self.source)
        if not match:
            raise ValueError("Missing builder " + name)
        start = self.source.index("{", match.start())
        end = matching(self.source, start, "{", "}")
        self.method_ranges[name] = [self.line(start), self.line(end)]
        return start + 1, end

    def line(self, position):
        return self.source.count("\n", 0, position) + 1

    def add_page(self, title, line, repeat=None, conditions=None):
        ident = self.scope + "." + slug(title)
        if any(p["id"] == ident for p in self.pages):
            raise ValueError("Duplicate page " + ident)
        self.page = {"id": ident, "scope": self.scope, "title": title, "order": 0,
                     "source_line": line, "groups": [], "repeat": repeat,
                     "split_multi_line": self.scope == "process", "option_label_at_right": self.scope == "process",
                     "conditions": conditions or [], "conditions_status": "runtime_not_evaluated", "fallback": False}
        self.pages.append(self.page)
        self.group = None

    def add_group(self, title, line):
        if self.page is None:
            raise ValueError("Group without page")
        ident = self.page["id"] + "." + slug(title)
        if any(g["id"] == ident for g in self.page["groups"]):
            raise ValueError("Duplicate group " + ident)
        self.group = {"id": ident, "title": title, "source_line": line, "rows": [],
                      "split_multi_line": self.page["split_multi_line"], "option_label_at_right": self.page["option_label_at_right"],
                      "desktop_label_width": None, "is_extruder_group": False}
        self.page["groups"].append(self.group)

    def option(self, key, index=None):
        if key not in self.schema:
            raise ValueError("Builder refers to unknown schema option " + str(key))
        d = self.schema[key]
        return {"key": key, "index": None if index in (None, "-1") else index,
                "label": d["label"], "unit": d["unit"], "mode": d["mode"],
                "label_source": "schema.label", "unit_source": "schema.unit"}

    def check_multi_nozzle_helper(self):
        """The file-level helper must still be a plain single-option line plus its mark."""
        at = self.raw.find("static void append_multi_nozzle_auto_line(")
        found = re.search(r"\)\s*\{([\s\S]*?)\n\}", self.raw[at:]) if at >= 0 else None
        body = re.sub(r"\s+", " ", found[1]).strip() if found else None
        if body != "Line line = group->create_single_option_line(key, path, index); line.multi_nozzle_auto = true; group->append_line(line);":
            raise ValueError("append_multi_nozzle_auto_line changed; review its expansion")

    def append_row(self, options, line, label=None, subline=False, kind="option", conditions=None):
        if self.group is None or not options:
            raise ValueError("Row without group or options at " + str(line))
        if label is None:
            label = options[0]["label"]
            if len(options) != 1:
                raise ValueError("Multi-option row has no explicit label")
            options[0]["label"] = ""
        ident = self.page["id"] + "." + "+".join(o["key"] for o in options)
        if ident in self.row_ids:
            raise ValueError("Duplicate row " + ident)
        self.row_ids.add(ident)
        # OG_CustomCtrl uses the first option's mode for a shared row.
        mode = options[0]["mode"]
        row = {"id": ident, "label": label, "options": options, "mode": mode,
               "subline": subline, "kind": kind, "source_line": line,
               "conditions": conditions or [], "conditions_status": "runtime_not_evaluated", "fallback": False}
        self.group["rows"].append(row)
        if ident in BACKPORT_ROWS:
            key, source_line = BACKPORT_ROWS[ident]
            added = self.append_row([self.option(key)], source_line)
            added["source_commit"] = BACKPORT_REVISION
        return row

    def parse_option(self, expression, bindings):
        expression = expression.strip()
        match = re.fullmatch(r"optgroup->get_option\(([\s\S]*)\)", expression)
        if match:
            args = split_args(match[1])
            return self.option(literal(args[0]), args[1] if len(args) > 1 else None)
        if expression in bindings:
            return copy.deepcopy(bindings[expression])
        raise ValueError("Unresolved option expression " + expression)

    def parse(self, name):
        start, end = self.method(name)
        text = self.source[start:end]
        uncommented = TOKEN.sub(lambda m: blank(m[0]) if m[0].startswith(("//", "/*")) else m[0], self.raw[start:end])
        for kind, value in re.findall(r"^\s*#(if|ifdef|ifndef|elif)\b([^\n]*)", uncommented, re.M):
            value = value.strip()
            if not (kind == "if" and value in ("0", "1") or kind == "ifdef" and value == "HAS_PRESSURE_EQUALIZER"):
                raise ValueError("Builder has an unhandled compile condition: " + kind + " " + value)
        # The override helper is expanded below from its literal key list. Its
        # lambda is a row factory, not a row to append at declaration time.
        if name.endswith("add_filament_overrides_page"):
            a = text.index("auto append_single_option_line")
            b = text.index("{", a)
            c = matching(text, b, "{", "}")
            text = text[:a] + blank(text[a:c + 1]) + text[c + 1:]
        # 2.9.1: the two auxiliary-fan groups come from one lambda (build_aux_fan_group) called with
        # each fan's title and keys. Its body is not rows of this method; each call is expanded
        # below from the body's own labels.
        aux_fan = None
        if "auto build_aux_fan_group" in text:
            a = text.index("auto build_aux_fan_group")
            b = text.index("{", text.index("]", a))
            c = matching(text, b, "{", "}")
            body = text[b:c + 1]
            rows = re.findall(r"aux_line\s*=\s*\{\s*L\((" + STRING + r")\)", body)
            layer = re.search(r"opt_layer\.opt\.label\s*=\s*L\((" + STRING + r")\);\s*opt_layer\.opt\.sidetext\s*=\s*L\((" + STRING + r")\);", body)
            speed = re.search(r"opt_speed\.opt\.label\s*=\s*L\((" + STRING + r")\);", body)
            keys = re.findall(r"get_option\((\w+)\)", body)
            if len(rows) != 2 or not layer or not speed or keys != ["initial_layers_key", "initial_speed_key", "full_speed_layer_key", "speed_key"]:
                raise ValueError("build_aux_fan_group changed; review its expansion")
            aux_fan = {"rows": [json.loads(r) for r in rows], "layer_label": json.loads(layer[1]), "layer_unit": json.loads(layer[2]),
                       "speed_label": json.loads(speed[1]), "source_line": self.line(start + a)}
            text = text[:a] + blank(text[a:c + 1]) + text[c + 1:]
        # 2.9.1: layer height and the line widths are appended through one lambda that makes an
        # ordinary single-option line and marks it "nozzle_diameter_mirror" (with mixed nozzle
        # sizes the desktop shows the value scaled for the other diameter beside it). The lambda's
        # body is not a row of this method; each call is one.
        if "auto append_nozzle_scaled_option" in text:
            a = text.index("auto append_nozzle_scaled_option")
            b = text.index("{", text.index("]", a))
            c = matching(text, b, "{", "}")
            body = re.sub(r"\s+", " ", text[b + 1:c]).strip()
            if body != "Line line = group->create_single_option_line(key, path); line.nozzle_diameter_mirror = true; group->append_line(line);":
                raise ValueError("append_nozzle_scaled_option changed; review its expansion")
            text = text[:a] + blank(text[a:c + 1]) + text[c + 1:]
        if name.endswith("build_kinematics_page"):
            a = text.index("if (m_use_silent_mode)")
            b = text.index("{", a)
            c = matching(text, b, "{", "}")
            self.unresolved.append({"kind": "custom_legend", "scope": "printer", "source_line": self.line(start + a),
                                    "reason": "Normal/Silent legend accompanies indexed columns only when silent mode is enabled; no schema key."})
            text = text[:a] + blank(text[a:c + 1]) + text[c + 1:]
        event = re.compile(
            r"(?P<page>\bpage\s*=\s*add_options_page\()|"
            r"(?P<group>\boptgroup\s*=\s*page->new_optgroup\()|"
            r"(?P<groupattr>\boptgroup->label_width\s*=\s*(?P<groupwidth>\d+)\s*;)|"
            r"(?P<bind>\b(?P<var>\w+)\s*=\s*optgroup->get_option\()|"
            r"(?P<attr>\b(?P<avar>\w+)\.opt\.(?P<property>label|sidetext|full_width|is_code|height|width)\s*=\s*(?P<value>[^;]+);)|"
            r"(?P<newrow>\b(?:Line\s+)?line\s*(?:=\s*)?(?:Line\s*)?\{)|"
            r"(?P<cell>\bline\.append_option\()|"
            r"(?P<single>optgroup->append_single_option_line\()|"
            r"(?P<row>optgroup->append_line\()|"
            r"(?P<widget>\bcreate_line_with_widget\()|"
            r"(?P<override>\badd_filament_overrides_page\()|"
            r"(?P<ams>\bbuild_ams_filament_time_options\()|"
            r"(?P<irregular>\bbuild_unregular_pages\()|"
            r"(?P<auxfan>\bbuild_aux_fan_group\()|"
            r"(?P<scaled>\bappend_nozzle_scaled_option\()|"
            r"(?P<multiauto>\bappend_multi_nozzle_auto_line\()|"
            r"(?P<motion>(?<!->)\bappend_option_line\()|"
            r"(?P<override_row>(?<!->)\bappend_single_option_line\(opt_key)"
        )
        bindings, pending, position = {}, None, 0
        while match := event.search(text, position):
            kind = next(k for k in ("page", "group", "groupattr", "bind", "attr", "newrow", "cell", "single", "row", "widget", "override", "ams", "irregular", "auxfan", "scaled", "multiauto", "motion", "override_row") if match[k])
            line = self.line(start + match.start())
            if kind == "groupattr":
                self.group["desktop_label_width"] = int(match["groupwidth"])
                position = match.end()
                continue
            if kind == "attr":
                if match["avar"] not in bindings:
                    raise ValueError("Unbound option property at " + str(line))
                option = bindings[match["avar"]]
                prop, value = match["property"], match["value"].strip()
                if prop in ("label", "sidetext"):
                    key = "label" if prop == "label" else "unit"
                    resolved = literal(value)
                    if resolved is None:
                        raise ValueError("Dynamic label at " + str(line))
                    option[key], option[key + "_source"] = resolved, "Tab.cpp:" + str(line)
                else:
                    option[prop] = value == "true" if value in ("true", "false") else value
                position = match.end()
                continue
            opener = text.index("{" if kind == "newrow" else "(", match.start())
            closer = matching(text, opener, "{" if kind == "newrow" else "(", "}" if kind == "newrow" else ")")
            args = split_args(text[opener + 1:closer])
            position = closer + 1
            if kind == "page":
                title = literal(args[0])
                repeat = None
                if title is None and args[0] == "page_name" and name.endswith("build_unregular_pages"):
                    title, repeat = "Extruder", "extruder"
                if title is None:
                    raise ValueError("Dynamic page at " + str(line))
                self.add_page(title, line, repeat)
                if repeat:
                    self.page["title_template"] = "Extruder %d"
                    self.page["title_source_line"] = 826
                if title == "Motion ability":
                    self.page["conditions"] = ["gcode_flavor in {marlin, marlin2, klipper}"]
            elif kind == "group":
                title = literal(args[0])
                if title is None:
                    raise ValueError("Dynamic group at " + str(line))
                self.add_group(title, line)
                if len(args) > 2 and int(args[2]) >= 0:
                    self.group["desktop_label_width"] = int(args[2])
                if len(args) > 3:
                    self.group["is_extruder_group"] = args[3] == "true"
            elif kind == "bind":
                bindings[match["var"]] = self.option(literal(args[0]), args[1] if len(args) > 1 else None)
            elif kind == "newrow":
                label = literal(args[0])
                if label is None:
                    raise ValueError("Unresolved row label at " + str(line))
                pending = {"label": label, "options": [], "source_line": line}
            elif kind == "cell":
                if pending is None:
                    raise ValueError("Cell without row at " + str(line))
                pending["options"].append(self.parse_option(args[0], bindings))
            elif kind == "single":
                key = literal(args[0])
                if key in ("max_volumetric_extrusion_rate_slope_positive", "max_volumetric_extrusion_rate_slope_negative") and key not in self.schema:
                    self.unresolved.append({"kind": "compile_guarded_row", "scope": self.scope, "source_line": line,
                                            "key": key, "condition": "HAS_PRESSURE_EQUALIZER",
                                            "reason": "Compile-guarded desktop row absent from the qualified FFF runtime schema."})
                    continue
                option = self.option(key, args[2] if len(args) > 2 else None) if key is not None else self.parse_option(args[0], bindings)
                self.append_row([option], line, subline=len(args) > 3 and args[3] == "true")
            elif kind == "scaled":
                key = literal(args[1]) if len(args) == 3 and args[0] == "optgroup" else None
                if key is None or literal(args[2]) is None:
                    raise ValueError("Unresolved nozzle-scaled row at " + str(line))
                self.append_row([self.option(key)], line)["nozzle_diameter_mirror"] = True
            elif kind == "multiauto":
                # 2.9.1: append_multi_nozzle_auto_line(optgroup, key[, path[, index]]) is an ordinary
                # single-option line marked "multi_nozzle_auto" (with mixed nozzle sizes the desktop
                # can leave the value to each nozzle). A file-level helper, checked once below.
                key = literal(args[1]) if 2 <= len(args) <= 4 and args[0] == "optgroup" else None
                if key is None or (len(args) > 2 and literal(args[2]) is None):
                    raise ValueError("Unresolved multi-nozzle row at " + str(line))
                self.check_multi_nozzle_helper()
                self.append_row([self.option(key, args[3] if len(args) > 3 else None)], line)["multi_nozzle_auto"] = True
            elif kind == "row":
                if args != ["line"] or pending is None:
                    raise ValueError("Unresolved appended row at " + str(line))
                self.append_row(pending["options"], pending["source_line"], pending["label"])
                pending = None
            elif kind == "widget":
                self.append_row([self.option(literal(args[1]))], line, kind="custom_widget")
            elif kind == "override":
                self.parse("TabFilament::add_filament_overrides_page")
            elif kind == "override_row":
                loop = re.search(r"for\s*\(const std::string opt_key\s*:\s*\{([\s\S]*?)\}\)", text[:match.start()])
                if not loop:
                    raise ValueError("Missing override key loop")
                for key in re.findall(STRING, loop[1]):
                    self.append_row([self.option(json.loads(key), "extruder_idx")], line, kind="nullable_override")
            elif kind == "ams":
                self.ams_rows()
            elif kind == "auxfan":
                # One call of the lambda: its group, then its two shared rows with the fan's own keys.
                title, keys = literal(args[0]), [literal(a) for a in args[1:5]]
                if aux_fan is None or title is None or len(args) != 5 or any(k is None for k in keys):
                    raise ValueError("Unresolved auxiliary fan group at " + str(line))
                self.add_group(title, line)
                self.append_row([self.option(keys[0]), self.option(keys[1])], line, aux_fan["rows"][0])
                layer, speed = self.option(keys[2]), self.option(keys[3])
                where = "Tab.cpp:" + str(aux_fan["source_line"])
                layer["label"], layer["label_source"], layer["unit"], layer["unit_source"] = aux_fan["layer_label"], where, aux_fan["layer_unit"], where
                speed["label"], speed["label_source"] = aux_fan["speed_label"], where
                self.append_row([layer, speed], line, aux_fan["rows"][1])
            elif kind == "irregular":
                # Final desktop order is insertion order, not call order: the
                # dynamic pages are inserted after Basic information and Gcode.
                self.parse("TabPrinter::build_kinematics_page")
                self.parse("TabPrinter::build_unregular_pages")
            elif kind == "motion":
                expression = args[1]
                key = literal(expression)
                if key:
                    keys = [key]
                elif expression == "speed_axis":
                    values = re.search(r"speed_axes\s*\{([^}]+)\}", text)[1]
                    keys = [json.loads(v) for v in re.findall(STRING, values)]
                else:
                    concat = re.fullmatch(r'(' + STRING + r')\s*\+\s*axis', expression)
                    axes = re.search(r"\baxes\s*\{([^}]+)\}", text)[1]
                    if not concat:
                        raise ValueError("Unresolved motion row " + expression)
                    keys = [json.loads(concat[1]) + json.loads(v) for v in re.findall(STRING, axes)]
                for key in keys:
                    options = [self.option(key, "0"), self.option(key, "1")]
                    options[0]["conditions"] = []
                    options[1]["conditions"] = ["silent_mode enabled"]
                    label = self.schema[key]["full_label"]
                    conditions = ["silent column depends on silent_mode"]
                    if key == "machine_max_acceleration_travel":
                        conditions.append("gcode_flavor in {gcfMarlinFirmware, gcfMarlinLegacy, gcfKlipper}")
                    self.append_row(options, line, label, kind="machine_limit", conditions=conditions)

    def ams_rows(self):
        start, end = self.method("TabPrinter::build_ams_filament_time_options")
        body = self.source[start:end]
        source = clean_source(CONFIG.read_text())
        def cases(name):
            match = re.search(r"\b" + name + r"\([^)]*\)\s*\{", source)
            a = source.index("{", match.start())
            b = matching(source, a, "{", "}")
            return dict(re.findall(r'case AmsTimeType::(\w+):\s*return\s*(' + STRING + ')', source[a:b]))
        titles, loads, unloads = (cases(n) for n in ("get_ams_type_display_name", "get_ams_load_time_key", "get_ams_unload_time_key"))
        types = re.search(r"get_ams_time_types\(\)[\s\S]*?types\s*=\s*\{([^}]+)\}", source)[1]
        order = re.findall(r"AmsTimeType::(\w+)", types)
        line = self.line(start + body.index('optgroup->append_single_option_line("default_ams_type")'))
        self.append_row([self.option("default_ams_type")], line, kind="dynamic_choice")
        line = self.line(start + body.index("Line line"))
        for name in order:
            options = [self.option(json.loads(loads[name])), self.option(json.loads(unloads[name]))]
            for option, label in zip(options, ("Load time", "Unload time")):
                option["label"], option["label_source"] = label, "TabPrinter::build_ams_filament_time_options"
            self.append_row(options, line, json.loads(titles[name]), kind="ams_timing", conditions=["selected printer supports AMS type " + name])

    def generate(self):
        for scope, method in (("process", "TabPrint::build"), ("filament", "TabFilament::build"), ("printer", "TabPrinter::build_fff")):
            self.scope = scope
            self.parse(method)
        printer_order = {"Basic information": 0, "Machine gcode": 1, "Motion ability": 2, "Extruder": 3, "Notes": 4}
        scopes = {"process": 0, "filament": 1, "printer": 2, "all": 3}
        original_order = {p["id"]: i for i, p in enumerate(self.pages)}
        self.pages.sort(key=lambda p: (scopes[p["scope"]], printer_order[p["title"]] if p["scope"] == "printer" else original_order[p["id"]]))
        placements = {key: [] for key in self.schema}
        for page in self.pages:
            for group in page["groups"]:
                for row in group["rows"]:
                    for option in row["options"]:
                        placements[option["key"]].append({"scope": page["scope"], "page": page["id"], "group": group["id"], "row": row["id"]})
        coverage = []
        fallback = {scope: [] for scope in scopes}
        for key, definition in sorted(self.schema.items()):
            known = placements[key]
            missing = [scope for scope in definition["preset_scopes"] if scope not in {p["scope"] for p in known}]
            if not known and not definition["preset_scopes"]:
                missing = ["all"]
            for scope in missing:
                fallback[scope].append(key)
            coverage.append({"key": key, "desktop_placements": known, "fallback_scopes": missing,
                             "status": "desktop" if known and not missing else "desktop_and_fallback" if known else "fallback",
                             "fallback_reason": "No active row in the inspected global FFF desktop builders for this schema scope." if missing else None})
        for scope, keys in fallback.items():
            if not keys:
                continue
            self.scope = scope
            self.add_page("Additional settings", 0)
            self.page["fallback"] = True
            self.add_group("Additional settings", 0)
            for key in keys:
                row = self.append_row([self.option(key)], 0)
                row["fallback"] = True
                row["conditions_status"] = "desktop_placement_unresolved"
        orders = {scope: 0 for scope in scopes}
        for page in self.pages:
            page["order"] = orders[page["scope"]]
            orders[page["scope"]] += 1
        return self.pages, coverage


def extruder_titles():
    """Reproduce the source's physical role/title lookup, not a guessed H2C label."""
    directory = SOURCE / "resources"
    names, inputs = {}, []
    for model_path in sorted((directory / "profiles/BBL/machine").glob("*.json")):
        model = json.loads(model_path.read_text())
        if model.get("type") != "machine_model" or not model.get("model_id"):
            continue
        printer_path = directory / "printers" / (model["model_id"] + ".json")
        if not printer_path.exists():
            continue
        versions = json.loads(printer_path.read_text())
        table = versions.get("00.00.00.00", {}).get("tool_head_display_names")
        if not table:
            continue
        # Tab::translate_category maps logical indices 0/1 to physical IDs1/0.
        titles = [table[str(role)]["extruder"][0] for role in (1, 0)]
        names[model["name"]] = titles
        inputs.extend([model_path, printer_path])
    return names, inputs


def validate_layout(result, schema):
    definitions = {d["key"]: d for d in schema["definitions"]}
    pages = result["pages"]
    known, visible = set(), set()
    actual_scopes = {k: set() for k in definitions}
    for page in pages:
        for group in page["groups"]:
            for row in group["rows"]:
                assert row["mode"] == row["options"][0]["mode"]
                for option in row["options"]:
                    key = option["key"]
                    assert key in definitions
                    visible.add(key)
                    actual_scopes[key].add(page["scope"])
                    if not page["fallback"]:
                        known.add(key)
    assert visible == set(definitions), "A schema key is not reachable from either desktop or fallback layout"
    for key, d in definitions.items():
        assert set(d["preset_scopes"]) <= actual_scopes[key], "A schema preset scope is not accounted for: " + key
    assert len(result["coverage"]) == len(definitions)
    assert result["summary"]["desktop_keys"] == len(known)
    # Independent semantic anchors catch lost helpers, inactive #else rows,
    # alphabetic sorting, and flattened multi-option structures.
    expected = {
        "process": ["Quality", "Strength", "Speed", "Support", "Others"],
        "filament": ["Filament", "Cooling", "Setting Overrides", "Advanced", "Notes", "Multi Filament"],
        "printer": ["Basic information", "Machine gcode", "Motion ability", "Extruder", "Notes"]}
    for scope, titles in expected.items():
        assert [p["title"] for p in pages if p["scope"] == scope and not p["fallback"]] == titles
    rows = {r["id"]: r for p in pages for g in p["groups"] for r in g["rows"]}
    for anchor, (key, line) in BACKPORT_ROWS.items():
        page = anchor.rsplit(".", 1)[0]
        assert rows[page + "." + key]["source_line"] == line
    temperature = rows["filament.filament.nozzle_temperature_initial_layer+nozzle_temperature"]
    assert temperature["label"] == "Nozzle"
    assert [o["label"] for o in temperature["options"]] == ["Initial layer", "Other layers"]
    assert len(rows["process.speed.overhang_1_4_speed+overhang_2_4_speed+overhang_3_4_speed+overhang_4_4_speed+overhang_totally_speed"]["options"]) == 5
    assert rows["process.strength.conformal_infill"]["subline"]
    assert rows["filament.cooling.full_fan_speed_layer"]["options"][0]["label"] == "At"
    assert result["extruder_titles_by_printer_model"]["Bambu Lab H2C"] == ["Left Extruder", "Right Extruder"]


def build(schema_path):
    schema = json.loads(schema_path.read_text())
    pin_path = schema_path.with_suffix(".source.json")
    pin = json.loads(pin_path.read_text())
    if pin["source_commit"] != PIN:
        raise ValueError("Schema provenance differs from the pinned upstream commit")
    if pin["settings_schema_sha256"] != hashlib.sha256(schema_path.read_bytes()).hexdigest():
        raise ValueError("Schema artifact hash differs from its source pin")
    _, overlays = reviewed_stack()
    expected = {f"src/libslic3r/{name}" for name in ("PrintConfig.cpp", "PrintConfig.hpp", "Config.cpp", "Config.hpp", "Preset.cpp", "Preset.hpp")}
    if set(pin["source_files_sha256"]) != expected or set(pin["producer_files_sha256"]) != expected:
        raise ValueError("Incomplete settings schema producer list")
    for relative, digest in pin["source_files_sha256"].items():
        overlay = overlays.get(relative)
        if hashlib.sha256((SOURCE / relative).read_bytes()).hexdigest() != digest or (overlay and overlay["before"] != digest):
            raise ValueError("Schema metadata source changed; requalify schema before layout generation: " + relative)
        if pin["producer_files_sha256"][relative] != (overlay["sha256"] if overlay else digest):
            raise ValueError("Patched settings producer changed; requalify schema before layout generation: " + relative)
    extractor = Extractor(schema)
    pages, coverage = extractor.generate()
    names, name_inputs = extruder_titles()
    inputs = [TAB, CONFIG, SOURCE / "src/libslic3r/PrintConfig.hpp",
              SOURCE / "src/slic3r/GUI/OptionsGroup.cpp", SOURCE / "src/slic3r/GUI/OptionsGroup.hpp",
              SOURCE / "src/slic3r/GUI/OG_CustomCtrl.cpp",
              SOURCE / "src/slic3r/GUI/DeviceCore/DevConfigUtil.cpp",
              SOURCE / "src/slic3r/GUI/DeviceCore/DevConfigUtil.h",
              SOURCE / "src/slic3r/GUI/DeviceCore/DevDefs.h", schema_path, pin_path] + name_inputs
    source_hashes = {p.relative_to(SOURCE).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
                     for p in inputs if p not in (schema_path, pin_path)}
    result = {"version": 1, "source_commit": PIN,
            "source_files_sha256": source_hashes,
            "settings_schema_sha256": pin["settings_schema_sha256"],
            "language": "English source labels; translated desktop strings are not captured",
            "extruder_titles_by_printer_model": names,
            "pages": pages, "coverage": coverage,
            "summary": {"schema_keys": len(coverage), "desktop_keys": sum(bool(c["desktop_placements"]) for c in coverage),
                        "fallback_only_keys": sum(not c["desktop_placements"] for c in coverage),
                        "rows": sum(len(g["rows"]) for p in pages for g in p["groups"]),
                        "desktop_pages": sum(not p["fallback"] for p in pages)},
            "source_methods": extractor.method_ranges,
            "unresolved_non_setting_elements": extractor.unresolved,
            "limits": ["Layout metadata is not a port of desktop visibility, dependency, inheritance, or validation behavior.",
                       "All rows retain schema mode; runtime toggle_options/ConfigManipulation predicates are not evaluated.",
                       "Extruder page is a repeatable template. Machine-limit index1 is conditional on silent mode.",
                       "Nullable override enable-checkbox behavior, custom printable-area widget, AMS dynamic choices, and preset actions need native implementations.",
                       "Additional settings is an explicit native fallback, not an asserted desktop page.",
                       "Object, part, layer, plate, and SLA-specific tab extensions are outside the global FFF layout; their schema keys remain explicitly covered by fallback."]}
    validate_layout(result, schema)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--schema", type=Path, default=DEFAULT_SCHEMA)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--check", action="store_true", help="Compare deterministic output without changing it")
    args = parser.parse_args()
    verify_upstream(SOURCE)
    result = build(args.schema.resolve())
    encoded = json.dumps(result, indent=2, ensure_ascii=False) + "\n"
    if args.check:
        if args.output.read_text() != encoded:
            raise SystemExit("Desktop settings layout is stale; regenerate and review source changes")
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(encoded)
    print(json.dumps(result["summary"], sort_keys=True))


if __name__ == "__main__":
    main()
