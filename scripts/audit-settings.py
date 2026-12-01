#!/usr/bin/env python3
"""Read-only inventory of the pinned schema and current native editing routes.

No build, native mutation, or network access. The optional output must be new.
This is an explicit parser for this pinned source, not a general C++ interpreter.
It inventories definitions and existing effective-config evidence, not successful
edit coverage. Non-PrintConfig product domains require their own inventories.
"""
import argparse
import collections
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
PIN = "56a57d00a591360cf41bf21383915ee5bf357be5"
SOURCE = ROOT / "source/BambuStudio-02.09.01.70"
STRING = r'"(?:\\.|[^"\\])*"'
TOKEN = re.compile(STRING + r"|'(?:\\.|[^'\\])*'|//[^\n]*|/\*[\s\S]*?\*/")
SCOPES = ("process", "filament", "printer")
MATERIAL_SCALARS = {"floats": "float", "ints": "int", "percents": "percent",
                    "floats_or_percents": "float_or_percent", "bools": "bool", "enums": "enum"}
MATERIAL_TEXT_KEYS = {"filament_type", "filament_vendor"}
READ_DIGESTS = {}


def strip_comments(text):
    return TOKEN.sub(lambda m: re.sub(r"[^\n]", " ", m[0]) if m[0].startswith(("//", "/*")) else m[0], text)


def read(relative):
    raw = (ROOT / relative).read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if relative in READ_DIGESTS and READ_DIGESTS[relative] != digest:
        raise RuntimeError("Source changed during static audit: " + relative)
    READ_DIGESTS[relative] = digest
    return raw.decode()


def strings(text):
    return [json.loads(m[0]) for m in re.finditer(STRING, text)]


def literal_array(source, variable):
    match = re.search(r"\b" + re.escape(variable) + r"\s*(?:=\s*)?\{([^}]+)\}", source)
    if not match:
        raise ValueError("Cannot find literal array " + variable)
    return strings(match[1])


def compact(text):
    return re.sub(r"\s+", "", text)


def swift_body(source, declaration):
    """Extract one known Swift declaration, ignoring braces inside literals."""
    matches = list(re.finditer(declaration + r"\s*\{", source))
    if len(matches) != 1:
        raise RuntimeError("Expected exactly one renderer declaration: " + declaration)
    start = matches[0].end()
    masked = TOKEN.sub(lambda match: re.sub(r"[^\n]", " ", match[0]), source)
    depth = 1
    for index in range(start, len(masked)):
        depth += (masked[index] == "{") - (masked[index] == "}")
        if depth == 0:
            return source[start:index]
    raise RuntimeError("Unterminated renderer declaration: " + declaration)


def require_branches(body, expected, name):
    """Fail on added/reordered route predicates, not just missing substrings."""
    conditions = [compact(value) for value in re.findall(r"\bif\s+([^{}]+)\{", body)]
    if conditions != [compact(value) for value in expected] or re.search(r"\b(?:switch|guard)\b", TOKEN.sub("", body)):
        raise RuntimeError("Unrecognized " + name + " branch structure; re-audit editing routes")


def editing_policy(settings, view, structural, runtime):
    """Recognize the bounded shared Swift policy and its actual row gate."""
    managed_match = re.search(r"profileManaged: Set<String>\s*=\s*\[([^]]+)\]", settings)
    helper = re.search(r"static func readOnlyReason\([^\n]+\{([\s\S]*?)\n    \}", settings)
    if not managed_match or not helper:
        raise RuntimeError("Missing shared setting policy; re-audit editing routes")
    managed_list = strings(managed_match[1])
    managed = set(managed_list)
    # Reviewed topology additions: filament_map_mode, filament_nozzle_map and
    # extruder_nozzle_stats_new. These must use validated profile composition,
    # never the generic serialized-option editor.
    if len(managed_list) != len(managed) or managed != structural or len(managed) != 23:
        raise RuntimeError("UI/core structural policy mismatch: " + repr({
            "UI_entries": len(managed_list), "UI_unique": len(managed),
            "expected_unique": 23, "different_keys": sorted(managed ^ structural)}))
    pattern = (r"\s*if profileManaged\.contains\(key\)\s*\{\s*return " + STRING + r"\s*\}\s*"
               r"if key == (" + STRING + r")\s*\{\s*return " + STRING + r"\s*\}\s*"
               r"if key\.hasPrefix\((" + STRING + r")\)\s*\|\|\s*\[([^]]+)\]\.contains\(key\)\s*\|\|\s*"
               r"\[([^]]+)\]\.contains\(where:\s*\{\s*key\.contains\(\$0\)\s*\}\)\s*\{\s*return " + STRING + r"\s*\}\s*"
               r"if definition\?\.readonly == true\s*\{\s*return " + STRING + r"\s*\}\s*return nil\s*")
    match = re.fullmatch(pattern, helper[1])
    if not match:
        raise RuntimeError("Unrecognized shared read-only policy; re-audit its complete control flow")
    required = ["if let reason = draft.readOnlyReason(for: item.key)", ".accessibilityAddTraits(.isStaticText)",
                "if item.isScalar && !item.multiline", "StudioComplexSettingEditor(item: item, draft: draft"]
    if any(pattern not in view for pattern in required) or "StudioSettingPolicy.readOnlyReason(for: key, definition: byKey[key])" not in settings:
        raise RuntimeError("Missing mandatory schema/policy gate in shared settings rows")
    readonly_row = swift_body(view, r'if let reason = draft.readOnlyReason\(for: item.key\) \?\? \(item.readonly \? ' + STRING + r' : nil\)')
    if re.search(r"\b(?:Button|TextField|StudioTextField|StudioNumericField|Toggle|Picker|editableControl|setFieldValue)\b", readonly_row):
        raise RuntimeError("Read-only settings row gained an action or editor; re-audit its protection")
    policy = {"profile_managed_keys": sorted(managed), "unsupported_key": json.loads(match[1]),
              "connection_prefix": json.loads(match[2]), "connection_keys": strings(match[3]),
              "connection_substrings": strings(match[4]), "structural_UI_core_equal": True,
              "upstream_readonly_flag_gates_UI": True}

    def disabled(key):
        if key in managed:
            return "profile_managed"
        if key == policy["unsupported_key"]:
            return "unsupported_post_process"
        if key.startswith(policy["connection_prefix"]) or key in policy["connection_keys"] or any(x in key for x in policy["connection_substrings"]):
            return "offline_connection_policy"
        if runtime.get(key, {}).get("readonly"):
            return "upstream_readonly"
        return None
    return policy, disabled


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def runtime_schema(result, definitions):
    """Match metadata producers and disclose other engine changes since testing."""
    result = result if result.is_absolute() else ROOT / result
    metadata_path = result / "settings-schema.json"
    tests_path = result / "settings-schema-tests.json"
    receipt_path = result / "evidence.json"
    metadata, tests, receipt = (json.loads(path.read_text()) for path in (metadata_path, tests_path, receipt_path))
    if metadata["version"] != 2 or not tests["success"] or receipt["test_exit_code"] != 0 or receipt["source_commit"] != PIN or receipt["source_status"]:
        raise RuntimeError("Runtime schema qualification did not pass against pristine pinned source")
    required_producers = {"src/libslic3r/" + name for name in
                          ("PrintConfig.cpp", "PrintConfig.hpp", "Config.cpp", "Config.hpp", "Preset.cpp", "Preset.hpp")}
    if not required_producers <= receipt["source_files_sha256"].keys():
        raise RuntimeError("Schema v2 evidence must hash all metadata producers, including Preset.cpp and Preset.hpp")
    if not {"core/ProfileCatalog.cpp", "core/ProfileCatalog.hpp", "tests/settings_schema_tests.cpp"} <= receipt["adapter_sources_sha256"].keys():
        raise RuntimeError("Schema qualification is missing adapter/test producer hashes")
    for filename, path in (("settings-schema.json", metadata_path), ("settings-schema-tests.json", tests_path)):
        if sha256(path) != receipt["artifacts_sha256"][filename]:
            raise RuntimeError("Runtime qualification artifact changed: " + filename)
    for base, field in ((SOURCE, "source_files_sha256"), (ROOT / "native", "adapter_sources_sha256")):
        for relative, digest in receipt[field].items():
            if sha256(base / relative) != digest:
                raise RuntimeError("Current source differs from runtime qualification: " + relative)
    build_path = ROOT / receipt["build_receipt"]
    build = json.loads(build_path.read_text())
    if not build["success"] or build["platform"] != "macos":
        raise RuntimeError("Runtime schema host build did not pass")
    engine_changes = ["native/" + relative for relative, digest in build["adapter_sources"].items()
                      if sha256(ROOT / "native" / relative) != digest]
    rows = metadata["definitions"]
    runtime = {row["key"]: row for row in rows}
    expected = {key for key, row in definitions.items() if row["technology"] != "SLA"}
    if len(runtime) != len(rows) or set(runtime) != expected or len(runtime) != 615:
        raise RuntimeError("Runtime/static FFF/common schema key sets do not match")
    type_names = {"float": "coFloat", "floats": "coFloats", "int": "coInt", "ints": "coInts", "string": "coString", "strings": "coStrings",
                  "percent": "coPercent", "percents": "coPercents", "float_or_percent": "coFloatOrPercent", "floats_or_percents": "coFloatsOrPercents",
                  "point": "coPoint", "points": "coPoints", "point3": "coPoint3", "bool": "coBool", "bools": "coBools", "enum": "coEnum", "enums": "coEnums",
                  "points_groups": "coPointsGroups", "ints_groups": "coIntsGroups"}
    differences = []
    modes = {"simple": "comSimple", "advanced": "comAdvanced", "expert": "comDevelop"}
    for key, row in runtime.items():
        scopes = row.get("preset_scopes")
        if not isinstance(scopes, list) or scopes != [scope for scope in SCOPES if scope in scopes]:
            raise RuntimeError("Invalid, duplicate or unordered runtime preset scopes: " + key)
        if not isinstance(row.get("full_label"), str) or type(row.get("per_material")) is not bool:
            raise RuntimeError("Missing schema v2 full label/material metadata: " + key)
        if row["per_material"] and ("filament" not in scopes or row["type"] not in
                                    ("floats", "ints", "strings", "percents", "floats_or_percents", "points", "bools", "enums", "points_groups", "ints_groups")):
            raise RuntimeError("Material cardinality contradicts runtime membership/type: " + key)
        if type_names[row["type"]] != definitions[key]["type"]:
            raise RuntimeError("Runtime/static type mismatch: " + key)
        for field in ("label", "full_label", "category", "mode", "nullable", "readonly"):
            value = modes[row[field]] if field == "mode" else row[field]
            if value != definitions[key][field]:
                differences.append({"key": key, "field": field, "static_parser": definitions[key][field], "runtime": value})
    for field, count in (("per_material", sum(row["per_material"] for row in rows)),
                         ("shared_preset_memberships", sum(len(row["preset_scopes"]) > 1 for row in rows))):
        if tests["coverage"].get(field) != count:
            raise RuntimeError("Runtime v2 test coverage does not match metadata: " + field)
    qualification = {"schema_path": str(metadata_path.relative_to(ROOT)), "schema_sha256": sha256(metadata_path),
                     "test_report": str(tests_path.relative_to(ROOT)), "test_report_sha256": sha256(tests_path),
                     "evidence_path": str(receipt_path.relative_to(ROOT)), "evidence_sha256": sha256(receipt_path),
                     "metadata_producer_hashes_current": True, "runtime_static_keys_and_types_equal": True,
                     "schema_version": 2, "scope_and_cardinality_source": "qualified runtime metadata",
                     "host_build_receipt": str(build_path.relative_to(ROOT)), "host_build_receipt_sha256": sha256(build_path),
                     "all_host_engine_sources_current": not engine_changes, "host_engine_sources_changed_since_test": engine_changes,
                     "coverage": tests["coverage"], "tests": tests["tests"], "enum_source_inconsistencies": metadata.get("warnings", []),
                     "static_metadata_parser_limits": differences}
    return runtime, qualification


def material_text_codec(settings):
    """Reject unreviewed changes to the bounded text codec and draft guards.

    These reviewed bodies preserve the two-key allowlist, exact selected-slot
    cardinality, readonly/context validation, lossless text serialization and
    sibling-preserving reset. A source digest is not runtime edit acceptance.
    """
    bodies = {
        r'enum StudioSettingStringVectorCodec':
            'c0e72e12abb2a131e9fd42419c9ae8479f1714dd979852e1edc6fd5cbd91b226',
        r'var scalarElementDefinition: StudioSettingDefinition\?':
            '02cfc538cc3878ed8f72777ac96fb1b6a0f2ddef88675e47a854e696363c6c49',
        r'func materialEditingIssue\(for key: String\) -> String\?':
            '02293aecff5deb6499db1cc2c2adbe1de619b9c4a920c311c3d7a1c8137fe365',
        r'func setMaterialValue\(_ raw: String, for key: String, index: Int\)':
            '2fa5312f0c1768acda4f0a8b978555382f880fe93590b2f30811205570cffa35',
        r'private func materialElements\(_ raw: String, for key: String\) -> \[String\]\?':
            '4e753a8a0744bb78c25b367de56d0ccae7775db149e351d0465865a707a19d47',
        r'private func serializedMaterialElements\(_ components: \[String\], for key: String\) -> String\?':
            '8bead0c8d36f16826f2c149824d15d4c828d8bb95c8577d56573374f10b38e2c',
        r'private func invalidMaterialValue\(for key: String\) -> String':
            '9890cb22acdfcc3904b760e0a5dc33b74bfbcda299dd31e63f7a43fd640bd46f',
        r'var changedValues: \[String: String\]':
            'bcb453044bf9a8a557cd82770a37a23101681ec794503a4c63d01ef12f92a3f5',
        r'private func validationError\(for raw: String, definition: StudioSettingDefinition\) -> String\?':
            '4da2347190ac8c07349004d70afcfc3b56cfe22173a076cac9125ab31941ca22',
        r'func validationError\(for key: String\) -> String\?':
            'e76130c2efc77adb735bd12f8faa3c2df4804df481ea5bf8ac197d7bad279128',
        r'private func normalized\(_ raw: String, for definition: StudioSettingDefinition\?\) -> String':
            'b6c88584f90b609de2d4e614e2c472fe59de70779d1b2018677266f7479193a7',
        r'func resetMaterial\(for key: String, index: Int\)':
            '90bcbcc0a50d3a5f65f07bdf019754ea46f1fd2a5bdd31eab22ecfb951e903ee',
        r'func materialValue\(for key: String, index: Int\) -> String':
            '953c9350edcb79d333efb6cf5315b4023d2af7a788dcd153a65c843acef87d45'
    }
    for declaration, expected in bodies.items():
        if hashlib.sha256(compact(swift_body(settings, declaration)).encode()).hexdigest() != expected:
            raise RuntimeError("Unrecognized material text codec/draft guard: " + declaration)
    return {"reviewed_body_sha256": bodies, "delimiter": ";", "quoted_C_style_escapes": True,
            "requires_exact_selected_material_cardinality": True, "empty_string_elements_allowed": True,
            "round_trip_validation_required": True, "readonly_and_context_validation_preserved": True,
            "unspaced_semicolon_values_rejected_if_not_round_trip_safe": True}


def decode_material_strings(serialized):
    """Mirror the source-matched UTF-8 codec for historical fixture cardinality."""
    raw = serialized.encode("utf-8")
    if not raw:
        return []
    result, index = [], 0
    while True:
        while index < len(raw) and raw[index] in (32, 9):
            index += 1
        if index == len(raw):
            return result
        entry = bytearray()
        if raw[index] == 34:
            index += 1
            while index < len(raw) and raw[index] != 34:
                byte = raw[index]
                if byte == 92:
                    index += 1
                    if index == len(raw):
                        return None
                    byte = {114: 13, 110: 10}.get(raw[index], raw[index])
                entry.append(byte)
                index += 1
            if index == len(raw):
                return None
            index += 1
        else:
            while index < len(raw) and raw[index] != 59:
                entry.append(raw[index])
                index += 1
        result.append(entry.decode("utf-8", errors="replace"))
        while index < len(raw) and raw[index] in (32, 9):
            index += 1
        if index == len(raw):
            return result
        if raw[index] != 59:
            return None
        index += 1
        if index == len(raw):
            return result + [""]


def ordinary_text_widget(widget, view, theme):
    """Source-review the UIKit text route separately from its UI acceptance."""
    digest = hashlib.sha256(compact(widget).encode()).hexdigest()
    # Reviewed 2026-10-13: inherits isEnabled, retains default UIKit keyboard,
    # revision-gated focus publication, material-context reset, marked-text and
    # selection guards, and simulator-only value-free focus diagnostics.
    if digest != "eb76a628a8231ef1b33a50e7bd43c1e8ee39ae0c40e6070625681d24635bc2d5":
        raise RuntimeError("Unrecognized ordinary text widget; re-audit keyboard, binding and focus semantics")
    # Text has a stable HStack outside the numeric AnyLayout. Its context key
    # includes the selected material slot, so a reused native control resets
    # its last-model-text guard when the slot changes, even for equal strings.
    helper = swift_body(view, r"private func textControl\(_ item: StudioSettingDefinition, availableWidth: CGFloat\) -> some View")
    if hashlib.sha256(compact(helper).encode()).hexdigest() != "835d6b4da2e9b7fd4ba03093a256a33dac3fb1c2c61b80752afdee6fb34868ca":
        raise RuntimeError("Unrecognized ordinary text layout, value binding, material context or focus routing")
    dispatch = '''else if !item.isNumeric { textControl(item, availableWidth: availableWidth) } else'''
    if compact(dispatch) not in compact(view):
        raise RuntimeError("Ordinary text control no longer has its separate nonnumeric dispatch")
    rows = swift_body(view, r"ScrollView")
    if hashlib.sha256(compact(rows).encode()).hexdigest() != "7358cc19db5856b796ba3bdc6c81c9980c4b83299a66c0d1a6f663145c61997f":
        raise RuntimeError("Unrecognized eager settings-row lifecycle; re-audit focused control identity")
    if not re.search(r"static let minimumTarget: CGFloat\s*=\s*44\b", theme):
        raise RuntimeError("Ordinary text control minimum touch target changed")
    nullable = swift_body(view, r"@ViewBuilder private func editableControl\(_ item: StudioSettingDefinition, availableWidth: CGFloat\) -> some View")
    if hashlib.sha256(compact(nullable).encode()).hexdigest() != "417f327c0427c879dfaca39ffa9719ad9464250fb326242fde31e0f895cf6134":
        raise RuntimeError("Unrecognized nullable control gate; Use automatic value must remain nullable-only")
    return {"path": "native/Studio/Sources/StudioTextField.swift", "reviewed_compact_source_sha256": digest,
            "system_alphabet_keyboard": True, "custom_numeric_pad": False,
            "shared_value_and_focus_bindings": True, "minimum_touch_target_points": 44,
            "marked_text_and_selection_preserved": True, "nullable_only_automatic_context_menu": True,
            "eager_settings_rows": True, "stable_HStack_text_layout": True,
            "material_slot_in_text_context_identity": True,
            "unchanged_model_text_snapshot_does_not_overwrite_native_edit": True,
            "focus_diagnostics": "Explicit flag and valid UUID in simulator only; entered text is not recorded",
            "evidence_role": "Static source contract, not successful first-tap, keyboard or persistence qualification"}


def renderer(settings, view, model, index_source):
    """Recognize this renderer's actual dispatch, never infer routes by key prefix."""
    scalar = re.search(r"var isScalar: Bool \{ \[([^]]+)\]\.contains\(type\) \}", settings)
    numeric = re.search(r"var isNumeric: Bool \{ \[([^]]+)\]\.contains\(type\) \}", settings)
    if not scalar or not numeric:
        raise RuntimeError("Shared renderer classification changed; re-audit it")
    intersection = swift_body(view, r"private var definitions: \[StudioSettingDefinition\]")
    expected = "model.settingDefinitions.filter { draft.baseline[$0.key] != nil && (presentation.scope == .all || $0.presetScopes.contains(presentation.scope.rawValue)) }"
    if compact(intersection) != compact(expected):
        raise RuntimeError("Unrecognized scope/effective-config intersection")
    required = ['source.indexedElementDefinition(at:', 'source.scalarElementDefinition ?? source',
                'item.type == "bool"', 'item.type == "enum" && !item.enumChoices.isEmpty',
                'ForEach(item.enumChoices) { Text($0.label).tag($0.value) }', 'StudioTextField(text: binding(item), title: item.title,',
                'TextEditor(text:', 'draft.errors[item.key]', 'editableControl(item, availableWidth: width)',
                'draft.materialValue(for: item.key, index: presentation.materialIndex)',
                'draft.setMaterialValue(raw, for: item.key, index: presentation.materialIndex)',
                'draft.resetMaterial(for: item.key, index: presentation.materialIndex)',
                'draft.indexedValue(for: item.key, index: index)', 'draft.setIndexedValue(raw, for: item.key, index: index)',
                'draft.resetIndexed(for: item.key, index: index)', 'StudioDesktopSettingsLayout.bundled?.pages',
                'desktopRow(row, group: group, width:', 'desktopLabel(row.label, item: first.item)']
    if any(pattern not in view for pattern in required):
        raise RuntimeError("Missing recognized desktop/indexed renderer contract")
    if 'command(["command": "settings_schema"])' not in model or 'settingDefinitions = schema.definitions' not in model or '(1...2).contains(schema.version)' not in model:
        raise RuntimeError("Model schema loading/version acceptance changed")
    if 'if let minimum = definition.minimum, number < minimum' not in settings or 'if let maximum = definition.maximum, number > maximum' not in settings:
        raise RuntimeError("Scalar draft no longer validates runtime bounds")
    text_widget = ordinary_text_widget(strip_comments(read("native/Studio/Sources/StudioTextField.swift")), view,
                                       strip_comments(read("native/Studio/Sources/StudioTheme.swift")))
    projection_maps = {}
    for name, declaration, gate in [
        ("material", r"var scalarElementDefinition: StudioSettingDefinition\?",
         'let scalarType = isMaterialTextVector ? "string" : scalarTypes[type] guard perMaterial, presetScopes.contains("filament"), let scalarType, scalarType == "string" || !enumChoices.contains(where: { $0.value.contains(",") }) else { return nil }'),
        ("indexed", r"func indexedElementDefinition\(at index: Int\) -> StudioSettingDefinition\?",
         'guard index >= 0, !perMaterial, let scalarType = scalarTypes[type], !enumChoices.contains(where: { $0.value.contains(",") }) else { return nil }')]:
        projection = swift_body(settings, declaration)
        match = re.search(r"let scalarTypes = \[([^]]+)\]", projection)
        pairs = re.findall(r"(" + STRING + r")\s*:\s*(" + STRING + r")", match[1] if match else "")
        mapping = {json.loads(key): json.loads(value) for key, value in pairs}
        if mapping != MATERIAL_SCALARS or len(pairs) != len(mapping) or compact(gate) not in compact(projection):
            raise RuntimeError("Unrecognized " + name + " scalar projection")
        if re.search(r"\b(?:if|switch)\b", TOKEN.sub("", projection)) or 'fullLabel: fullLabel' not in projection:
            raise RuntimeError("Unrecognized " + name + " projection control flow")
        projection_maps[name] = mapping
    text_projection = swift_body(settings, r"var isMaterialTextVector: Bool")
    expected_text_projection = '''type == "strings" && perMaterial && presetScopes.contains("filament")
        && ["filament_type", "filament_vendor"].contains(key)'''
    if compact(text_projection) != compact(expected_text_projection):
        raise RuntimeError("Unrecognized material text allowlist/cardinality/scope gate")
    material_text_contract = material_text_codec(settings)
    exact_helpers = {
        r"private func isMaterialControl\(_ item: StudioSettingDefinition\) -> Bool": 'item.perMaterial && item.isScalar',
        r"private func editingIssue\(_ item: StudioSettingDefinition\) -> String\?":
            'if let index = item.elementEditingIndex { return draft.indexedEditingIssue(for: item.key, index: index) } return isMaterialControl(item) ? draft.materialEditingIssue(for: item.key) : nil',
        r"private func fieldValue\(_ item: StudioSettingDefinition\) -> String":
            'if let index = item.elementEditingIndex { return draft.indexedValue(for: item.key, index: index) } return isMaterialControl(item) ? draft.materialValue(for: item.key, index: presentation.materialIndex) : draft.value(for: item.key)',
        r"private func setFieldValue\(_ raw: String, _ item: StudioSettingDefinition\)":
            'if let index = item.elementEditingIndex { draft.setIndexedValue(raw, for: item.key, index: index) } else if isMaterialControl(item) { draft.setMaterialValue(raw, for: item.key, index: presentation.materialIndex) } else { draft.setValue(raw, for: item.key) } commitMessage = nil',
        r"private func isDisplayedChanged\(_ item: StudioSettingDefinition\) -> Bool":
            'if let index = item.elementEditingIndex { return draft.isIndexedChanged(for: item.key, index: index) } return isMaterialControl(item) ? draft.isMaterialChanged(for: item.key, index: presentation.materialIndex) : draft.isChanged(item.key)'
    }
    for declaration, expected in exact_helpers.items():
        if compact(swift_body(view, declaration)) != compact(expected):
            raise RuntimeError("Unrecognized indexed/material dispatch: " + declaration)
    for name, checks in [
        (r"func materialEditingIssue\(for key: String\) -> String\?", [
            'if let contextIssue { return contextIssue }', 'guard byKey[key]?.scalarElementDefinition != nil else',
            'guard let components = materialElements(for: key), materialCount > 0, components.count == materialCount else',
            'if byKey[key]?.isMaterialTextVector != true, components.contains(where:']),
        (r"func indexedEditingIssue\(for key: String, index: Int\? = nil\) -> String\?", [
            'if let contextIssue { return contextIssue }', 'guard byKey[key]?.indexedElementDefinition(at: 0) != nil else',
            'components.count == original.split(separator: ",", omittingEmptySubsequences: false).count',
            'if let index, !components.indices.contains(index)'])]:
        issue = compact(swift_body(settings, name))
        if any(compact(check) not in issue for check in checks) or 'components.contains(where:' not in issue:
            raise RuntimeError("Unrecognized vector cardinality/context gate: " + name)
    require_branches(swift_body(view, r"@ViewBuilder private func desktopCell\(_ item: StudioSettingDefinition, option: StudioDesktopSettingsLayout.Option,\s*width: CGFloat, showLabel: Bool, resolutionIssue: String\? = nil\) -> some View"),
                     ['showLabel && !option.label.isEmpty',
                      'let reason = draft.readOnlyReason(for: item.key) ?? (item.readonly ? "Defined by the selected printer profile." : nil)',
                      'let issue = resolutionIssue ?? editingIssue(item)', 'item.isScalar && !item.multiline',
                      'isDisplayedChanged(item)', 'let error = draft.errors[item.key]'], "desktop cell")
    require_branches(swift_body(view, r"@ViewBuilder private func editableControl\(_ item: StudioSettingDefinition, availableWidth: CGFloat\) -> some View"),
                     ['item.nullable && item.type == "bool"',
                      'item.nullable && fieldValue(item).trimmingCharacters(in: .whitespaces) == "nil" && item.isNumeric',
                      'item.nullable'], "nullable controls")
    require_branches(swift_body(view, r"@ViewBuilder private func control\(_ item: StudioSettingDefinition, availableWidth: CGFloat\) -> some View"),
                     ['item.type == "bool"', 'item.type == "enum" && !item.enumChoices.isEmpty', 'item.nullable',
                      '!(item.nullable && current == "nil") && !item.enumChoices.contains(where:', '!item.isNumeric', 'item.isNumeric', 'focused',
                      'focusedKey == controlKey(item)',
                      'item.type == "float_or_percent"', '!item.unit.isEmpty'], "scalar controls")
    extra_readonly = re.search(r'readonly: element.readonly \|\| \[([^]]+)\]\.contains\(element.key\)', view)
    if not extra_readonly or set(strings(extra_readonly[1])) != {"extruder_printable_area", "extruder_printable_height"}:
        raise RuntimeError("Desktop placement read-only additions changed")
    if '!fullLabel.isEmpty ? fullLabel' not in settings or 'Text(title.isEmpty ? item.label : title)' not in view:
        raise RuntimeError("Desktop short labels / standalone full-label dispatch changed")
    if 'row.mode == "expert" || (!presentation.advanced && row.mode != "simple")' not in view:
        raise RuntimeError("Desktop mode filter changed")
    resolution = re.search(r'let resolution: StudioDesktopSettingIndex.Resolution = ([\s\S]+?)\n\s*let index: Int\?', view)
    expected = '''source.indexedElementDefinition(at: 0) == nil ? .wholeValue :
        StudioDesktopSettingIndex.resolve(key: source.key, sourceIndex: option.index,
            extruderIndex: group.extruderIndex, motionExtruderIndex: min(motionExtruderIndex, nozzleCount - 1),
            processExtruderIndex: min(processExtruderIndex, nozzleCount - 1), values: draft.values)'''
    if not resolution or compact(resolution[1]) != compact(expected):
        raise RuntimeError("Unrecognized desktop index eligibility/selection dispatch; re-audit before counting routes")
    # These source-reviewed bodies expand extruder pages and carry a resolver
    # result into the displayed definition. Reject changes instead of silently
    # assuming that the Python route model still describes them.
    layout_bodies = {
        r'@ViewBuilder private func desktopRow\(_ row: StudioDesktopSettingsLayout.Row, group: StudioDesktopSettingsLayout.Group, width: CGFloat\) -> some View':
            "2c23561ee87d443cb51e5838099a161c2b3a19354a82b25620226da7efa15277",
        r'private func desktopCells\(_ items: \[DesktopItem\], width: CGFloat, columns: Int, spacing: CGFloat\) -> some View':
            "72c13d63239eceb5795b5d09c5160243f1e4cca27b0ca346fdcea3192d2c4484",
        r'private var desktopPages: \[StudioDesktopSettingsLayout.Page\]':
            "fd8b4c5bd9b08e41cde97e72acf9f7213448a8c9894871b32d0e614bc2af5892"
    }
    for declaration, expected in layout_bodies.items():
        if hashlib.sha256(compact(swift_body(view, declaration)).encode()).hexdigest() != expected:
            raise RuntimeError("Unrecognized desktop placement/projection body: " + declaration)
    adapter = strip_comments(read("native/Studio/Sources/StudioDesktopSettingsLayout.swift"))
    if hashlib.sha256(compact(adapter).encode()).hexdigest() != "1a808ea540c142c4b9f82b0dfa0f74b2b05d7d095434bb7b04a4a1e14ba10e91":
        raise RuntimeError("Desktop layout expansion changed; re-audit its scope, index and repeat semantics")
    index_contract = index_resolver(index_source)
    return {"scalar_types": strings(scalar[1]), "numeric_types": strings(numeric[1]),
            "material_scalar_types": projection_maps["material"], "indexed_scalar_types": projection_maps["indexed"],
            "material_text_vector_keys": sorted(MATERIAL_TEXT_KEYS), "material_text_codec": material_text_contract,
            "ordinary_text_widget": text_widget,
            "desktop_additional_readonly_keys": strings(extra_readonly[1]),
            "index_resolver": index_contract,
            "per_material_route_requires_matching_effective_cardinality": True,
            "indexed_route_requires_verified_layout_index_and_matching_vector_context": True,
            "nullable_controls": "Automatic/On/Off for bool; Automatic choice for enum; Automatic/custom entry for numeric",
            "runtime_definition_intersected_with_effective_config": True,
            "bounds_and_enum_choices_from_runtime": True, "preset_scopes_from_runtime": True,
            "desktop_short_labels_and_order_from_manifest": True, "simple_advanced_mode_filter": True,
            "search_includes_Develop_and_bypasses_some_visibility_filters": True,
            "runtime_condition_parity": "partial; full desktop dependency state machine is not evaluated",
            "scope": "whole_project"}


def index_resolver(source):
    """Source-match exact upstream domains and the bounded native resolver.

    Function-body digests intentionally fail on any unreviewed branch or error
    change. Whitespace/comments may change. This is a versioned source audit,
    not a promise that arbitrary future Swift can be interpreted by Python.
    """
    upstream = strip_comments(read("source/BambuStudio-02.09.01.70/src/libslic3r/PrintConfig.cpp"))
    domains = {}
    for swift, cpp in (("physicalExtruderKeys", "printer_extruder_options"),
                       ("printerVariantKeys", "printer_options_with_variant_1"),
                       ("motionVariantKeys", "printer_options_with_variant_2"),
                       ("processVariantKeys", "print_options_with_variant")):
        match = re.search(r'static let ' + swift + r': Set<String> = \[([^]]+)\]', source)
        values = strings(match[1]) if match else []
        if not values or len(values) != len(set(values)) or set(values) != set(literal_array(upstream, cpp)):
            raise RuntimeError("Indexed domain differs from pinned upstream: " + swift)
        domains[swift] = sorted(values)
    bodies = {
        r'static func resolve\(key: String, sourceIndex: String\?, extruderIndex: Int\?,\s*motionExtruderIndex: Int\?, processExtruderIndex: Int = 0,\s*values: \[String: String\]\) -> Resolution':
            "f847b5ffca50f15682e883d4ff991312654a6b883c7ff7b85d4415eaf4f4eb31",
        r'private static func tokens\(_ raw: String\?\) -> \[String\]\?':
            "1bc087afb76b148e6568cdf32db3013788288f6de4d9871e681d67fd328a7c08"
    }
    for declaration, expected in bodies.items():
        if hashlib.sha256(compact(swift_body(source, declaration)).encode()).hexdigest() != expected:
            raise RuntimeError("Unrecognized indexed resolver control flow: " + declaration)
    return {"domains": domains, "domain_sets_equal_upstream": True,
            "compact_variant_ids_required": "1...N in physical nozzle order",
            "physical_and_variant_count": "N", "motion_count": "2N with Normal/Silent adjacent",
            "unknown_or_hybrid_variants": "blocked", "selected_extruder_default": 0}


def indexed_resolution(key, placement, values, domains):
    """Mirror the source-matched resolver at selected physical extruder zero.

    Exact N/2N shape also establishes the same index rule for the other physical
    selections. This inventories routes; it does not execute Swift or evaluate
    desktop dependency visibility.
    """
    def tokens(raw):
        entries = [value.strip() for value in raw.split(",")] if raw is not None else []
        return entries if entries and all(entries) else None

    source_index = placement["index"]
    if source_index is None:
        return {"status": "whole_value"}
    memberships = {name: key in keys for name, keys in domains.items()}
    if not any(memberships.values()):
        return {"status": "blocked", "reason": "unknown_index_domain"}
    nozzles = tokens(values.get("nozzle_diameter"))
    if not nozzles:
        return {"status": "blocked", "reason": "missing_nozzle_layout"}
    count = len(nozzles)
    physical = memberships["physicalExtruderKeys"]
    process = memberships["processVariantKeys"]
    motion = memberships["motionVariantKeys"]
    if not physical:
        ids = tokens(values.get("print_extruder_id" if process else "printer_extruder_id"))
        if not ids or len(ids) != count or any(not re.fullmatch(r'[+-]?\d+', value) or int(value) != index + 1 for index, value in enumerate(ids)):
            return {"status": "blocked", "reason": "unresolved_variant_ids"}
    if process:
        if source_index != "0":
            return {"status": "blocked", "reason": "unsupported_process_index"}
        index, expected = 0, count
    elif motion:
        if source_index not in ("0", "1"):
            return {"status": "blocked", "reason": "unsupported_motion_index"}
        index, expected = int(source_index), count * 2
    else:
        if source_index == "extruder_idx":
            if placement["repeat"] != "extruder":
                return {"status": "blocked", "reason": "missing_extruder_selection"}
            index = 0
        else:
            index = int(source_index)
        if index >= count:
            return {"status": "blocked", "reason": "index_out_of_bounds"}
        expected = count
    entries = tokens(values.get(key))
    if entries is None or len(entries) != expected:
        return {"status": "blocked", "reason": "vector_cardinality_mismatch", "expected_count": expected,
                "actual_count": len(entries) if entries is not None else None}
    return {"status": "element", "selected_extruder": 0, "index": index, "expected_count": expected}


def desktop_layout(runtime):
    path = ROOT / "native/Studio/Resources/DesktopSettingsLayout.json"
    layout = json.loads(path.read_text())
    if layout["version"] != 1 or layout["source_commit"] != PIN:
        raise RuntimeError("Unknown desktop layout version/source")
    for relative, digest in layout["source_files_sha256"].items():
        if sha256(ROOT / relative) != digest:
            raise RuntimeError("Desktop manifest source changed: " + relative)
    coverage = {row["key"]: row for row in layout["coverage"]}
    if len(coverage) != len(layout["coverage"]) or set(coverage) != set(runtime):
        raise RuntimeError("Desktop layout must account for every runtime key exactly once")
    placements, fallbacks, indexed = collections.defaultdict(list), collections.defaultdict(set), set()
    desktop_rows = fallback_rows = 0
    by_scope = collections.defaultdict(lambda: collections.Counter())
    for page in layout["pages"]:
        scope = page["scope"]
        if scope not in (*SCOPES, "all") or page.get("repeat") not in (None, "extruder"):
            raise RuntimeError("Unknown desktop page scope/repeat form")
        by_scope[scope]["fallback_pages" if page["fallback"] else "desktop_page_templates"] += 1
        for group in page["groups"]:
            if not page["fallback"]: by_scope[scope]["desktop_groups"] += 1
            for row in group["rows"]:
                if page["fallback"] != row["fallback"] or not row["options"]:
                    raise RuntimeError("Invalid fallback/empty row")
                if page["fallback"]: fallback_rows += 1
                else: desktop_rows += 1
                by_scope[scope]["fallback_rows" if page["fallback"] else "desktop_rows"] += 1
                for option in row["options"]:
                    key, index = option["key"], option["index"]
                    if key not in runtime or index not in (None, "0", "1", "extruder_idx"):
                        raise RuntimeError("Unknown desktop option/index form: " + str(option))
                    if page["fallback"]:
                        fallbacks[key].add(scope)
                    else:
                        placements[key].append({"scope": scope, "page": page["id"], "group": group["id"], "row": row["id"],
                                                "index": index, "repeat": page.get("repeat"),
                                                "mode": row["mode"], "source_line": row["source_line"]})
                        definition = runtime[key]
                        if index is not None and not definition["per_material"] and definition["type"] in MATERIAL_SCALARS and not any("," in c["value"] for c in definition["enum_choices"]):
                            indexed.add(key)
    for key, definition in runtime.items():
        expected = set(definition["preset_scopes"] or ["all"]) - {p["scope"] for p in placements[key]}
        if fallbacks[key] != expected or set(coverage[key]["fallback_scopes"]) != expected:
            raise RuntimeError("Desktop fallback membership differs from runtime: " + key)
        if bool(coverage[key]["desktop_placements"]) != bool(placements[key]):
            raise RuntimeError("Desktop placement coverage mismatch: " + key)
    summary = {"schema_keys": len(runtime), "desktop_keys": sum(bool(placements[key]) for key in runtime),
               "fallback_only_keys": sum(not placements[key] for key in runtime),
               "rows": desktop_rows + fallback_rows,
               "desktop_pages": sum(not p["fallback"] for p in layout["pages"])}
    if summary != layout["summary"] or summary != {"schema_keys": 615, "desktop_keys": 463, "fallback_only_keys": 152, "rows": 595, "desktop_pages": 16}:
        raise RuntimeError("Pinned desktop layout coverage changed")
    return {"path": str(path.relative_to(ROOT)), "sha256": sha256(path), "summary": summary,
            "desktop_template_rows": desktop_rows, "fallback_row_occurrences": fallback_rows,
            "scope_counts": dict(by_scope), "indexed_vector_candidate_keys": sorted(indexed),
            "source_hashes_current": True, "unresolved_non_setting_elements": layout["unresolved_non_setting_elements"],
            "limits": layout["limits"], "placements": dict(placements),
            "fallback_scopes": {key: sorted(value) for key, value in fallbacks.items()}}


def schema():
    relative = "source/BambuStudio-02.09.01.70/src/libslic3r/PrintConfig.cpp"
    source = strip_comments(read(relative))
    definitions = {}
    duplicates = []
    literal_calls = 0
    generated = 0
    axis_generated = 0
    methods = list(re.finditer(r"void\s+PrintConfigDef::(\w+)\s*\(", source))
    for index, method in enumerate(methods):
        name = method[1]
        if name not in ("init_common_params", "init_fff_params", "init_sla_params"):
            continue
        technology = {"init_common_params": "common", "init_fff_params": "FFF", "init_sla_params": "SLA"}[name]
        start = method.start()
        end = methods[index + 1].start() if index + 1 < len(methods) else len(source)
        body = source[start:end]
        calls = list(re.finditer(r"this->(add(?:_nullable)?)\s*\(([^;\n]+)\)\s*;", body))
        if len(calls) != len(re.findall(r"this->add(?:_nullable)?\s*\(", body)):
            raise ValueError("Unparsed declaration syntax in " + name)
        for inactive in re.finditer(r"#if\s+0\b([\s\S]*?)#endif", body):
            if re.search(r"this->add(?:_nullable)?\s*\(", inactive[1]):
                raise ValueError("Inactive declarations require explicit preprocessing")
        for cindex, call in enumerate(calls):
            line = source.count("\n", 0, start + call.start()) + 1
            block = body[call.end(): calls[cindex + 1].start() if cindex + 1 < len(calls) else len(body)]
            literal = re.fullmatch(r'\s*"([^"\\]+)"\s*,\s*(co\w+)\s*', call[2])
            axis = re.fullmatch(r'\s*"(machine_max_(?:speed|acceleration|jerk)_)"\s*\+\s*axis.name\s*,\s*(co\w+)\s*', call[2])
            if not literal and not axis:
                if call[1] != "add_nullable" or call[2].strip() != "opt_key, it_opt->second.type":
                    raise ValueError("Unaccounted dynamic schema declaration at " + str(line))
                prior = body[:call.start()]
                loops = list(re.finditer(r"for\s*\(auto& opt_key\s*:\s*(\w+)\)", prior))
                variable = loops[-1][1]
                if variable not in ("filament_extruder_override_keys", "filament_overhang_override_keys"):
                    raise ValueError("Unknown generated option family")
                for key in literal_array(source, variable):
                    parent = definitions[key.removeprefix("filament_")]
                    record = {**parent, "key": key, "line": line, "technology": "FFF", "generated_from": parent["key"],
                              "nullable": True, "mode": "comAdvanced", "category": ""}
                    if variable == "filament_overhang_override_keys":
                        record["category"] = parent["category"]
                        record["nullable"] = parent["nullable"]
                    elif key in ("filament_retraction_length", "filament_z_hop", "filament_long_retractions_when_cut", "filament_retraction_distances_when_cut"):
                        record["mode"] = "comSimple"
                    if key in definitions:
                        raise ValueError("Generated key collision: " + key)
                    definitions[key] = record
                    generated += 1
                continue
            key, option_type = literal.groups() if literal else (axis[1] + "x", axis[2])
            literal_calls += bool(literal)
            if key in definitions:
                duplicates.append({"key": key, "first_line": definitions[key]["line"], "later_line": line})
            record = definitions.get(key, {"key": key, "mode": "comSimple", "category": "", "nullable": False,
                                           "readonly": False, "label": "", "full_label": "", "enum_values": []})
            record.update(type=option_type, technology=technology, line=line)
            for field in ("label", "full_label", "category"):
                values = re.findall(r"def->" + field + r'\s*=\s*(?:L\()?\s*("(?:\\.|[^"\\])*")', block)
                if values:
                    record[field] = json.loads(values[-1])
            modes = re.findall(r"def->mode\s*=\s*(com\w+)", block)
            if modes:
                record["mode"] = modes[-1]
            for field in ("nullable", "readonly"):
                values = re.findall(r"def->" + field + r"\s*=\s*(true|false)", block)
                if values:
                    record[field] = values[-1] == "true"
            for field in ("min", "max"):
                values = re.findall(r"def->" + field + r"\s*=\s*([-+\d.eE]+)\s*;", block)
                if values:
                    record[field] = float(values[-1])
            enum_values = re.findall(r'def->enum_values\.(?:push_back|emplace_back)\(\s*("(?:\\.|[^"\\])*")\s*\)', block)
            if enum_values:
                record["enum_values"] = [json.loads(x) for x in enum_values]
            definitions[key] = record
            if axis:
                # These are the four literal AxisDefault entries directly above
                # the loop; fail if the pinned generator changes its axis set.
                axis_body = re.search(r"std::vector<AxisDefault> axes\s*\{([\s\S]+?)\n\s*\};", body)
                axes = re.findall(r'\{\s*"([xyze])"', axis_body[1])
                if axes != ["x", "y", "z", "e"]:
                    raise ValueError("Machine-axis generator changed")
                for suffix in axes:
                    derived_key = axis[1] + suffix
                    definitions[derived_key] = {**record, "key": derived_key, "generated_axis": suffix}
                    axis_generated += 1
    return definitions, {"literal_add_sites": literal_calls, "generated_nullable_keys": generated, "generated_axis_keys": axis_generated,
                         "duplicate_adds": duplicates, "unique_keys": len(definitions)}


def historical_index(definitions):
    """Reconcile the prior lexical index, retaining its inactive/CLI entries."""
    index_path = "planning/evidence/CONFIG_SCHEMA_INDEX.md"
    rows = [(key, kind, int(line)) for key, kind, line in re.findall(
        r"^\| `([^`]+)` \| (\w+) \| (\d+) \|$", read(index_path), re.M)]
    if not rows:
        raise RuntimeError("Missing historical lexical index rows")
    source = read("source/BambuStudio-02.09.01.70/src/libslic3r/PrintConfig.cpp")
    original, active = source.splitlines(), strip_comments(source).splitlines()
    methods = [(source.count("\n", 0, match.start()) + 1, match[1]) for match in re.finditer(
        r"^(?:void\s+)?((?:PrintConfigDef|CLI\w+ConfigDef)::\w+)\([^\n]*", source, re.M)]
    groups = collections.defaultdict(list)
    for key, kind, line in rows:
        if not re.search(r'this->add\s*\(\s*"' + re.escape(key) + r'"\s*,\s*co' + re.escape(kind) + r'\s*\)', original[line - 1]):
            raise RuntimeError("Historical declaration no longer matches source at " + str(line))
        method = next((name for start, name in reversed(methods) if start <= line), None)
        if not method:
            raise RuntimeError("Historical declaration has no known owner")
        state = "active" if re.search(r"this->add\s*\(", active[line - 1]) else "commented"
        groups[method + "/" + state].append(key)
    old_keys = {key for key, _, _ in rows}
    historical_only = sorted(old_keys - definitions.keys())
    registry_only = sorted(definitions.keys() - old_keys)
    return {"path": index_path, "rows": len(rows), "unique_literal_keys": len(old_keys),
            "by_owner_and_state": {key: {"count": len(value), "keys": value} for key, value in groups.items()},
            "historical_only_keys": historical_only, "registry_generated_keys_absent_from_history": registry_only,
            "reconciliation": {"historical_unique": len(old_keys), "historical_only": len(historical_only),
                               "registry_only": len(registry_only), "registry_unique": len(definitions)}}


def main():
    READ_DIGESTS.clear()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--runtime-result", type=Path, required=True,
                        help="Fresh passing schema-v2 host result directory with hash-matched evidence.json, including Preset.cpp/.hpp producer hashes")
    args = parser.parse_args()
    revision = subprocess.check_output(["git", "-C", str(SOURCE), "rev-parse", "HEAD"], text=True).strip()
    if revision != PIN:
        raise RuntimeError("Audit parser is pinned to " + PIN)
    if subprocess.check_output(["git", "-C", str(SOURCE), "status", "--porcelain"], text=True).strip():
        raise RuntimeError("Pinned upstream source is not pristine")
    definitions, method = schema()
    if method["unique_keys"] != 691:
        raise RuntimeError("Pinned registry inventory changed")
    runtime, qualification = runtime_schema(args.runtime_result, definitions)
    settings = strip_comments(read("native/Studio/Sources/StudioSettings.swift"))
    view = strip_comments(read("native/Studio/Sources/StudioSettingsView.swift"))
    model = strip_comments(read("native/Studio/Sources/StudioModel.swift"))
    index_source = strip_comments(read("native/Studio/Sources/StudioDesktopSettingIndex.swift"))
    structural = set(literal_array(strip_comments(read("native/core/ProfileCatalog.cpp")), "structural"))
    selectors = {"printer_settings_id", "print_settings_id", "filament_settings_id", "filament_map", "curr_bed_type"}
    policy, disabled = editing_policy(settings, view, structural, runtime)
    render = renderer(settings, view, model, index_source)
    layout = desktop_layout(runtime)
    indexed_candidates = set(layout["indexed_vector_candidate_keys"])

    def disabled_reason(key):
        return disabled(key) or ("desktop_profile_geometry" if key in render["desktop_additional_readonly_keys"] else None)

    def material_text_projection(row):
        return (row["per_material"] and "filament" in row["preset_scopes"] and row["type"] == "strings"
                and row["key"] in render["material_text_vector_keys"])

    def material_projection(row):
        return (material_text_projection(row) or
                (row["per_material"] and "filament" in row["preset_scopes"] and row["type"] in render["material_scalar_types"]
                 and not any("," in choice["value"] for choice in row["enum_choices"])))

    if {key for key, row in runtime.items() if material_text_projection(row)} != MATERIAL_TEXT_KEYS:
        raise RuntimeError("Qualified runtime metadata does not support the exact two material text fields")

    def render_kind(key, values=None, materials=None):
        if disabled_reason(key):
            return "disabled_in_UI"
        row = runtime[key]
        projected = material_projection(row)
        text_projected = material_text_projection(row)
        if projected and values is not None:
            components = decode_material_strings(values[key]) if text_projected else values[key].split(",")
            if (components is None or materials < 1 or len(components) != materials
                    or (not text_projected and any(not value.strip() for value in components))):
                return "material_cardinality_blocked"
        indexed = key in indexed_candidates
        if indexed and values is not None:
            resolutions = [indexed_resolution(key, placement, values, render["index_resolver"]["domains"])
                           for placement in layout["placements"][key] if placement["index"] is not None]
            if not any(result["status"] == "element" for result in resolutions):
                return "indexed_context_blocked"
        kind = "string" if text_projected else (render["material_scalar_types"][row["type"]] if projected or indexed else row["type"])
        if kind not in render["scalar_types"] or (row["multiline"] and not (projected or indexed)):
            return "complex_serialized_editor"
        prefix = "material_inline_" if projected else ("indexed_inline_" if indexed else "inline_")
        if kind == "bool":
            return prefix + ("nullable_picker" if row["nullable"] else "toggle")
        if kind == "enum" and row["enum_choices"]:
            return prefix + "picker"
        if kind in render["numeric_types"]:
            return prefix + ("numeric_or_automatic" if row["nullable"] else "numeric")
        return prefix + "text"

    def scope_groups(keys):
        return {**{scope: sorted(key for key in keys if scope in runtime[key]["preset_scopes"]) for scope in SCOPES},
                "all": sorted(keys), "unclassified": sorted(key for key in keys if not runtime[key]["preset_scopes"])}

    fixtures = {
        "X1C_two_material_project": "native/results/document-oracle-20261012-02/sliced/effective-config.json",
        "H2C_two_material_two_nozzle": "native/results/document-h2c-20261012-01/sliced/effective-config.json",
        "H2C_default_one_material": "native/results/document-h2c-default-20261012-01/sliced/effective-config.json",
    }
    profiles = {}
    for name, path in fixtures.items():
        values = json.loads(read(path))
        unknown = sorted(set(values) - runtime.keys())
        if unknown:
            raise ValueError("Effective keys absent from qualified FFF/common runtime schema: " + repr(unknown))
        mapping = values.get("filament_map", "")
        if not re.fullmatch(r"[1-9]\d*(?:,[1-9]\d*)*", mapping):
            raise RuntimeError("Cannot establish ordered material count from fixture filament_map: " + name)
        materials = len(mapping.split(","))
        suffixes = ("toggle", "nullable_picker", "picker", "numeric", "numeric_or_automatic", "text")
        groups = {prefix + suffix: [] for prefix in ("inline_", "material_inline_", "indexed_inline_") for suffix in suffixes}
        groups.update({key: [] for key in ("complex_serialized_editor", "disabled_in_UI", "material_cardinality_blocked", "indexed_context_blocked")})
        for key in sorted(values):
            groups[render_kind(key, values, materials)].append(key)
        counts = {key: len(value) for key, value in groups.items()}
        scopes = scope_groups(values)
        scalar_controls = sum(count for key, count in counts.items() if key.startswith("inline_"))
        material_controls = sum(count for key, count in counts.items() if key.startswith("material_inline_"))
        indexed_controls = sum(count for key, count in counts.items() if key.startswith("indexed_inline_"))
        index_checks = {key: [{"placement": placement, **indexed_resolution(key, placement, values, render["index_resolver"]["domains"])}
                             for placement in layout["placements"][key] if placement["index"] is not None]
                        for key in sorted(indexed_candidates & values.keys())}
        profiles[name] = {"path": path, "sha256": sha256(ROOT / path), "effective_keys": len(values),
                          "evidence_role": "Historical effective-config fixture used to inventory current static rendering routes; not fresh edit qualification",
                          "materials_from_filament_map": materials, "selected_bed": values.get("curr_bed_type", ""),
                          "editor_groups": groups, "editor_group_counts": counts,
                          "inline_controls": scalar_controls + material_controls + indexed_controls,
                          "scalar_inline_controls": scalar_controls, "typed_material_inline_controls": material_controls,
                          "typed_indexed_inline_controls": indexed_controls,
                          "indexed_placement_context_checks": index_checks,
                          "preset_scope_keys": scopes, "preset_scope_counts": {key: len(keys) for key, keys in scopes.items()},
                          "desktop_mapped_effective_keys": sorted(key for key in values if layout["placements"][key]),
                          "fallback_only_effective_keys": sorted(key for key in values if not layout["placements"][key]),
                          "disabled_reason_counts": dict(collections.Counter(disabled_reason(key) for key in groups["disabled_in_UI"])),
                          "dedicated_selector_keys": sorted(set(values) & selectors),
                          "schema_keys_absent_from_effective_config": sorted(definitions.keys() - values.keys()),
                          "FFF_common_keys_absent_from_effective_config": sorted(runtime.keys() - values.keys())}
    union_effective = set().union(*(set(json.loads(read(path))) for path in fixtures.values()))
    for key, record in definitions.items():
        record["native_dedicated_selector"] = key in selectors
        record["native_raw_override_structurally_blocked"] = key in structural
        record["native_UI_disabled_reason"] = disabled_reason(key)
        record["present_in_audited_effective_configs"] = key in union_effective
        if key in runtime:
            record["runtime_metadata"] = runtime[key]
            record["native_render_candidate_if_effective"] = render_kind(key)
            record["desktop_placements"] = layout["placements"][key]
            record["desktop_fallback_scopes"] = layout["fallback_scopes"].get(key, [])
    def histogram(rows, field):
        return dict(sorted(collections.Counter(v[field].strip() or "(uncategorized)" if isinstance(v[field], str) else str(v[field]) for v in rows).items()))
    paths = ["source/BambuStudio-02.09.01.70/src/libslic3r/" + x for x in ("PrintConfig.cpp", "PrintConfig.hpp", "Config.hpp", "Config.cpp", "Preset.cpp", "Preset.hpp")]
    paths += ["native/scripts/audit-settings.py", "planning/evidence/CONFIG_SCHEMA_INDEX.md",
              "native/core/ProfileCatalog.cpp", "native/core/ProfileCatalog.hpp", "native/core/DocumentSession.cpp",
              "native/core/DocumentTriangleBudget.hpp", "native/core/Engine.cpp",
              "native/tests/settings_schema_tests.cpp", "native/Studio/Sources/StudioSettings.swift", "native/Studio/Sources/StudioSettingsView.swift",
              "native/Studio/Sources/StudioView.swift", "native/Studio/Sources/StudioNumericField.swift", "native/Studio/Sources/StudioTextField.swift", "native/Studio/Sources/StudioTheme.swift",
              "native/Studio/Sources/StudioModel.swift", "native/Studio/Sources/StudioTypes.swift",
              "native/Studio/Sources/StudioDesktopSettingsLayout.swift", "native/Studio/Sources/StudioDesktopSettingIndex.swift",
              "native/Studio/Resources/DesktopSettingsLayout.json", "native/scripts/generate-desktop-settings-layout.py",
              "source/BambuStudio-02.09.01.70/src/slic3r/GUI/Tab.cpp", "source/BambuStudio-02.09.01.70/src/slic3r/GUI/ConfigManipulation.cpp"]
    registry_scopes = scope_groups(runtime)
    report = {"schema_version": 6, "source_commit": PIN, "method": method,
              "scope": "Pinned registry inventory, qualified runtime metadata, and static shared-renderer routes; not qualification of every setting or full desktop product parity",
              "source_sha256": {path: sha256(ROOT / path) for path in paths},
              "static_source_snapshot_verified_unchanged": True,
              "historical_lexical_index": historical_index(definitions),
              "by_technology": histogram(definitions.values(), "technology"), "by_type": histogram(definitions.values(), "type"),
              "FFF_common_categories": histogram(runtime.values(), "category"), "FFF_common_types": histogram(runtime.values(), "type"),
              "FFF_common_modes": histogram(runtime.values(), "mode"),
              "runtime_schema_qualification": qualification, "shared_renderer": render,
              "desktop_layout": layout,
              "registry_render_candidate_counts_if_effective": dict(sorted(collections.Counter(render_kind(key) for key in runtime).items())),
              "runtime_preset_scope_keys": registry_scopes,
              "runtime_preset_scope_counts": {key: len(keys) for key, keys in registry_scopes.items()},
              "runtime_per_material_vectors": sum(row["per_material"] for row in runtime.values()),
              "runtime_typed_material_candidates": sum(material_projection(row) for row in runtime.values()),
              "runtime_typed_material_text_candidate_keys": sorted(MATERIAL_TEXT_KEYS),
              "runtime_typed_indexed_candidates": len(indexed_candidates), "selector_keys": sorted(selectors),
              "runtime_bound_examples": {key: {field: runtime[key][field] for field in ("type", "minimum", "maximum") if field in runtime[key]}
                                         for key in ("wall_loops", "layer_height", "sparse_infill_density", "sparse_infill_anchor", "seam_slope_start_height")},
              "native_readonly_policy": policy, "structural_raw_override_blocklist": sorted(structural), "profiles": profiles,
              "qualification_limits": ["Renderer route counts are static, not evidence that all edits work or affect slicing correctly.",
                                       "Only current effective keys are rendered; catalog definitions are not independent completed controls.",
                                       "Typed material route counts count option definitions, not options multiplied by filament slots; valid current cardinality is required.",
                                       "Indexed route counts count keys with at least one source placement resolving at physical extruder zero; exact N/2N shape and compact IDs are required. They are not counts of visible cells or successful edits.",
                                       "Registry-wide indexed counts are candidates without an effective configuration; fixture checks retain each placement and any blocked context.",
                                       "Desktop mapping is source page/group/row placement, not complete conditional visibility, layout appearance or custom-widget parity.",
                                       "Scope, Simple/Advanced, printer, dependency and search visibility filters are not evaluated in route totals; they describe available source dispatch before visibility.",
                                       "Preset memberships overlap and describe ownership, not selected-printer applicability or per-object scope.",
                                       "Only filament_type and filament_vendor use the allowlisted material text codec; other string vectors, remaining vectors, geometry and multiline values retain serialized editing; protected geometry remains read-only.",
                                       "Complete dependencies, applicability, inherited/default reset, object/part scope and full product domains remain open.",
                                       "UI policy consumes upstream readonly metadata; this does not add a core readonly authorization boundary.",
                                       "The engine host tests do not qualify simulator or physical-device UX."],
              "definitions": dict(sorted(definitions.items()))}
    for path, digest in {**report["source_sha256"], **READ_DIGESTS}.items():
        if sha256(ROOT / path) != digest:
            raise RuntimeError("Source changed during static audit; no report written: " + path)
    payload = json.dumps(report, indent=2) + "\n"
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with args.output.open("x") as output:
            output.write(payload)
        print(json.dumps({"output": str(args.output), "schema": method, "by_technology": report["by_technology"],
                          "profiles": {key: {"effective_keys": value["effective_keys"], **value["editor_group_counts"]} for key, value in profiles.items()},
                          "runtime_schema_version": qualification["schema_version"],
                          "runtime_preset_scope_counts": report["runtime_preset_scope_counts"],
                          "runtime_per_material_vectors": report["runtime_per_material_vectors"],
                          "runtime_typed_material_candidates": report["runtime_typed_material_candidates"],
                          "desktop_layout_summary": layout["summary"],
                          "runtime_typed_indexed_candidates": report["runtime_typed_indexed_candidates"],
                          "runtime_metadata_qualified": True,
                          "all_host_engine_sources_current": qualification["all_host_engine_sources_current"],
                          "enum_source_inconsistencies": qualification["enum_source_inconsistencies"]}))
    else:
        print(payload, end="")


if __name__ == "__main__":
    main()
