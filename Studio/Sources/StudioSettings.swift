import UIKit
import Foundation
import Combine

struct StudioSettingChoice: Codable, Identifiable, Equatable {
    let value: String
    let label: String
    var id: String { value }
}

/// Describes serialized effective values from the pinned slicer schema. The
/// schema does not provide desktop dependencies or inherited/default values.
/// Bambu Studio's rules for dependent process settings, evaluated by the core
/// on the current project (the desktop's toggle_print_fff_options): which
/// settings are hidden, which are shown but not editable, and which setting
/// controls which. Empty when the core cannot evaluate them.
struct StudioSettingRules: Equatable {
    private(set) var hidden: Set<String> = []
    private(set) var disabled: Set<String> = []
    /// A setting → the settings whose value shows, hides, enables or disables it.
    private(set) var parents: [String: Set<String>] = [:]
    /// Changes whenever the rules do; part of the settings layout cache keys.
    private(set) var version = 0

    static let none = StudioSettingRules()
    init() {}

    init(_ raw: [String: Any]) {
        guard (raw["available"] as? NSNumber)?.boolValue == true else { return }
        hidden = Set(raw["hidden"] as? [String] ?? [])
        disabled = Set(raw["disabled"] as? [String] ?? [])
        for (parent, children) in raw["controls"] as? [String: [String]] ?? [:] {
            for child in children { parents[child, default: []].insert(parent) }
        }
        var hasher = Hasher()
        hasher.combine(hidden.sorted()); hasher.combine(disabled.sorted())
        for child in parents.keys.sorted() { hasher.combine(child); hasher.combine(parents[child]!.sorted()) }
        version = hasher.finalize()
    }

    /// How deep each row of a group sits under the rows that control it:
    /// 0 for an ordinary row, 1 for a setting whose controller is an earlier
    /// row of the same group, 2 for a setting under one of those. Row ids map
    /// to their option keys in display order.
    func levels(rows: [(id: String, keys: [String])]) -> [String: Int] {
        var levelOfKey: [String: Int] = [:], result: [String: Int] = [:]
        for row in rows {
            let controllers = row.keys.flatMap { parents[$0] ?? [] }.compactMap { levelOfKey[$0] }
            let level = controllers.max().map { min($0 + 1, 2) } ?? 0
            for key in row.keys { levelOfKey[key] = level }
            if level > 0 { result[row.id] = level }
        }
        return result
    }
}

/// Bambu Studio's dropdown pictures (resources/images/param_<choice>.svg on the
/// desktop), bundled as the "Patterns" images by scripts/generate-pattern-pictures.py.
@MainActor enum StudioChoicePictures {
    private static var known: [String: String?] = [:]
    /// The asset name for a choice value, or nil when the desktop has no picture for it.
    static func asset(for value: String) -> String? {
        if let cached = known[value] { return cached }
        let name = "Patterns/" + value
        let found: String? = UIImage(named: name) == nil ? nil : name
        known[value] = found
        return found
    }
    /// The choices of one dropdown that have a picture.
    static func assets(for values: [String]) -> [String: String] {
        values.reduce(into: [:]) { result, value in if let name = asset(for: value) { result[value] = name } }
    }
}

struct StudioSettingDefinition: Codable, Identifiable, Equatable {
    let key: String
    let type: String
    let label: String
    let category: String
    let description: String
    let unit: String
    let minimum: Double?
    let maximum: Double?
    let mode: String
    let enumChoices: [StudioSettingChoice]
    let readonly: Bool
    let nullable: Bool
    let multiline: Bool
    let aliases: [String]
    let presetScopes: [String]
    let perMaterial: Bool
    let fullLabel: String
    let elementEditingIndex: Int?

    var id: String { key }
    var title: String {
        // Desktop groups supply context that is absent in search/scoped lists.
        // These names follow the pinned PrintConfig definitions and tooltips.
        let contextualNames = ["fan_min_speed": "Minimum fan speed", "fan_max_speed": "Maximum fan speed",
                               "additional_cooling_fan_speed": "Auxiliary fan speed",
                               // Tab.cpp groups these under Recommended nozzle temperature.
                               "nozzle_temperature_range_low": "Recommended minimum nozzle temperature",
                               "nozzle_temperature_range_high": "Recommended maximum nozzle temperature",
                               "min_layer_height": "Minimum layer height", "max_layer_height": "Maximum layer height",
                               "overhang_1_4_speed": "Overhang speed · 10%", "overhang_2_4_speed": "Overhang speed · 25%",
                               "overhang_3_4_speed": "Overhang speed · 50%", "overhang_4_4_speed": "Overhang speed · 75%",
                               "overhang_totally_speed": "Overhang speed · 100%",
                               "filament_flush_temp_fast": "Fast purge flush temperature"]
        if let name = contextualNames[key] { return name }
        let name = !fullLabel.isEmpty ? fullLabel : (label.isEmpty ? StudioSettingPolicy.title(for: key) : label)
        // Upstream uses identical full labels for different bed surfaces. Keep
        // the exact schema metadata, but distinguish these controls in search,
        // accessibility and All settings as well as their grouped presentation.
        let surfaces = ["cool_plate_temp": "Cool Plate", "eng_plate_temp": "Engineering Plate",
                        "hot_plate_temp": "High Temp Plate", "textured_plate_temp": "Textured PEI Plate",
                        "supertack_plate_temp": "Supertack Plate"]
        let base = key.hasSuffix("_initial_layer") ? String(key.dropLast("_initial_layer".count)) : key
        return surfaces[base].map { name + " · " + $0 } ?? name
    }
    var isScalar: Bool { ["float", "int", "percent", "float_or_percent", "bool", "enum", "string"].contains(type) }
    var isNumeric: Bool { ["float", "int", "percent", "float_or_percent"].contains(type) }

    /// A read-only summary for standalone lists, where desktop group labels
    /// and the selected nozzle are absent. This never changes the stored value.
    func valueSummary(_ raw: String, context: [String: String]) -> String {
        func formatted(_ value: String) -> String {
            if value == "nil" { return "Not set" }
            if ["bool", "bools"].contains(type) { return value == "1" ? "On" : value == "0" ? "Off" : value }
            if let choice = enumChoices.first(where: { $0.value == value }) { return choice.label }
            return unit.isEmpty || value.isEmpty || value.hasSuffix("%") ? value : value + " " + unit
        }
        if ["points", "point", "point3"].contains(type),
           let rows = StudioStructuredSetting.rows(raw, type: type) {
            if rows.isEmpty { return "Not set" }
            if type == "points" {
                let values = rows.map { $0.compactMap(Double.init) }
                if ["printable_area", "bed_shape", "bed_exclude_area"].contains(key),
                   values.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }) {
                    let xs = values.map { $0[0] }, ys = values.map { $0[1] }
                    let width = xs.max()! - xs.min()!, height = ys.max()! - ys.min()!
                    if width.isFinite && height.isFinite {
                        let size = [width, height].map { $0.formatted(.number.precision(.fractionLength(0...3))) }.joined(separator: " × ")
                        return "\(rows.count) points · \(size) mm"
                    }
                }
                return StudioDisplayFormat.pointSummary(raw, type: type) ?? raw
            }
            if let coordinates = rows.first {
                return zip(["X", "Y", "Z"], coordinates).map { "\($0) \($1)" }.joined(separator: " · ")
                    + (unit.isEmpty ? "" : " " + unit)
            }
        }
        let entries = raw.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if StudioDesktopSettingIndex.processVariantKeys.contains(key), entries.count > 1 {
            let titles = StudioDesktopSettingsLayout.bundled?.extruderTitlesByPrinterModel[context["printer_model"] ?? ""] ?? []
            return entries.enumerated().map { index, value in
                let resolution = StudioDesktopSettingIndex.resolve(key: key, sourceIndex: "0", extruderIndex: nil,
                    motionExtruderIndex: nil, processExtruderIndex: index, values: context)
                let label: String
                if resolution == .element(index) {
                    label = titles.indices.contains(index) ? titles[index] : "Extruder \(index + 1)"
                } else { label = "Value \(index + 1)" }
                return label + ": " + formatted(value)
            }.joined(separator: " · ")
        }
        return formatted(raw)
    }

    /// Only resolved material vectors with a supported element codec can use
    /// an indexed control. Text projection is deliberately limited to these two
    /// plain-text filament fields; scripts and other string vectors stay intact.
    var scalarElementDefinition: StudioSettingDefinition? {
        let scalarTypes = ["floats": "float", "ints": "int", "percents": "percent",
                           "floats_or_percents": "float_or_percent", "bools": "bool", "enums": "enum"]
        let scalarType = isMaterialTextVector ? "string" : scalarTypes[type]
        guard perMaterial, presetScopes.contains("filament"), let scalarType,
              scalarType == "string" || !enumChoices.contains(where: { $0.value.contains(",") }) else { return nil }
        return StudioSettingDefinition(key: key, type: scalarType, label: label, category: category,
                                       description: description, unit: unit, minimum: minimum, maximum: maximum,
                                       mode: mode, enumChoices: enumChoices, readonly: readonly, nullable: nullable,
                                       multiline: false, aliases: aliases, presetScopes: presetScopes, perMaterial: true,
                                       fullLabel: fullLabel)
    }

    var isMaterialTextVector: Bool {
        type == "strings" && perMaterial && presetScopes.contains("filament")
            && ["filament_type", "filament_vendor"].contains(key)
    }

    /// The layout must supply a verified source index. This projection does not
    /// infer extruder, motion-mode, or variant indices from an option name.
    func indexedElementDefinition(at index: Int) -> StudioSettingDefinition? {
        let scalarTypes = ["floats": "float", "ints": "int", "percents": "percent",
                           "floats_or_percents": "float_or_percent", "bools": "bool", "enums": "enum"]
        guard index >= 0, !perMaterial, let scalarType = scalarTypes[type],
              !enumChoices.contains(where: { $0.value.contains(",") }) else { return nil }
        return StudioSettingDefinition(key: key, type: scalarType, label: label, category: category,
                                       description: description, unit: unit, minimum: minimum, maximum: maximum,
                                       mode: mode, enumChoices: enumChoices, readonly: readonly, nullable: nullable,
                                       multiline: false, aliases: aliases, presetScopes: presetScopes,
                                       perMaterial: false, fullLabel: fullLabel, elementEditingIndex: index)
    }

    init(key: String, type: String, label: String, category: String, description: String, unit: String,
         minimum: Double?, maximum: Double?, mode: String, enumChoices: [StudioSettingChoice],
         readonly: Bool, nullable: Bool, multiline: Bool, aliases: [String],
         presetScopes: [String] = [], perMaterial: Bool = false, fullLabel: String = "", elementEditingIndex: Int? = nil) {
        self.key = key; self.type = type; self.label = label; self.category = category
        self.description = description; self.unit = unit; self.minimum = minimum; self.maximum = maximum
        self.mode = mode; self.enumChoices = enumChoices; self.readonly = readonly; self.nullable = nullable
        self.multiline = multiline; self.aliases = aliases; self.presetScopes = presetScopes; self.perMaterial = perMaterial
        self.fullLabel = fullLabel
        self.elementEditingIndex = elementEditingIndex
    }

    enum CodingKeys: String, CodingKey {
        case key, type, label, category, description, unit, minimum, maximum, mode
        case enumChoices = "enum_choices"
        case presetScopes = "preset_scopes"
        case perMaterial = "per_material"
        case fullLabel = "full_label"
        case elementEditingIndex = "element_editing_index"
        case readonly, nullable, multiline, aliases
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(key: try values.decode(String.self, forKey: .key),
                  type: try values.decode(String.self, forKey: .type),
                  label: try values.decode(String.self, forKey: .label),
                  category: try values.decode(String.self, forKey: .category),
                  description: try values.decode(String.self, forKey: .description),
                  unit: try values.decode(String.self, forKey: .unit),
                  minimum: try values.decodeIfPresent(Double.self, forKey: .minimum),
                  maximum: try values.decodeIfPresent(Double.self, forKey: .maximum),
                  mode: try values.decode(String.self, forKey: .mode),
                  enumChoices: try values.decode([StudioSettingChoice].self, forKey: .enumChoices),
                  readonly: try values.decode(Bool.self, forKey: .readonly),
                  nullable: try values.decode(Bool.self, forKey: .nullable),
                  multiline: try values.decode(Bool.self, forKey: .multiline),
                  aliases: try values.decode([String].self, forKey: .aliases),
                  presetScopes: try values.decodeIfPresent([String].self, forKey: .presetScopes) ?? [],
                  perMaterial: try values.decodeIfPresent(Bool.self, forKey: .perMaterial) ?? false,
                  fullLabel: try values.decodeIfPresent(String.self, forKey: .fullLabel) ?? "",
                  elementEditingIndex: try values.decodeIfPresent(Int.self, forKey: .elementEditingIndex))
    }
}

/// ConfigOptionString uses the pinned slicer's C-style codec, not JSON quoting.
/// Decode only at the editor boundary; the engine still receives serialized text.
enum StudioSettingStringCodec {
    static func decode(_ serialized: String) -> String? {
        let bytes = Array(serialized.utf8)
        var result: [UInt8] = [], index = 0
        while index < bytes.count {
            var byte = bytes[index]
            if byte == 92 {
                index += 1
                guard index < bytes.count else { return nil }
                byte = bytes[index]
                if byte == 114 { byte = 13 }
                else if byte == 110 { byte = 10 }
            }
            result.append(byte); index += 1
        }
        return String(decoding: result, as: UTF8.self)
    }

    static func encode(_ text: String) -> String {
        var result: [UInt8] = []
        for byte in text.utf8 {
            switch byte {
            case 13: result.append(contentsOf: [92, 114])
            case 10: result.append(contentsOf: [92, 110])
            case 34, 92: result.append(contentsOf: [92, byte])
            default: result.append(byte)
            }
        }
        return String(decoding: result, as: UTF8.self)
    }
}

/// Mirrors ConfigOptionStrings' escape_strings_cstyle/unescape_strings_cstyle
/// in pinned libslic3r/Config.cpp. Delimiters are semicolons, not commas; only
/// quoted entries unescape backslashes. Keep UTF-8 bytes intact around syntax.
enum StudioSettingStringVectorCodec {
    /// The editor always quotes entries. The upstream minimal encoder leaves
    /// a bare semicolon ambiguous; scripts must never turn into extra entries.
    static func encodeForEditor(_ entries: [String]) -> String {
        entries.map { "\"" + StudioSettingStringCodec.encode($0) + "\"" }.joined(separator: ";")
    }

    static func decode(_ serialized: String) -> [String]? {
        let bytes = Array(serialized.utf8)
        guard !bytes.isEmpty else { return [] }
        var result: [String] = []
        var index = 0
        while true {
            while index < bytes.count && (bytes[index] == 32 || bytes[index] == 9) { index += 1 }
            if index == bytes.count { return result }
            var entry: [UInt8] = []
            if bytes[index] == 34 {
                index += 1
                while index < bytes.count && bytes[index] != 34 {
                    var byte = bytes[index]
                    if byte == 92 {
                        index += 1
                        guard index < bytes.count else { return nil }
                        byte = bytes[index]
                        if byte == 114 { byte = 13 }
                        else if byte == 110 { byte = 10 }
                    }
                    entry.append(byte)
                    index += 1
                }
                guard index < bytes.count else { return nil }
                index += 1
            } else {
                while index < bytes.count && bytes[index] != 59 {
                    entry.append(bytes[index])
                    index += 1
                }
            }
            result.append(String(decoding: entry, as: UTF8.self))
            while index < bytes.count && (bytes[index] == 32 || bytes[index] == 9) { index += 1 }
            if index == bytes.count { return result }
            guard bytes[index] == 59 else { return nil }
            index += 1
            if index == bytes.count { return result + [""] }
        }
    }

    static func encode(_ entries: [String]) -> String {
        entries.map { entry in
            let bytes = Array(entry.utf8)
            let shouldQuote = (entries.count == 1 && bytes.isEmpty)
                || bytes.contains { [32, 9, 92, 34, 13, 10].contains($0) }
            guard shouldQuote else { return entry }
            var encoded: [UInt8] = [34]
            for byte in bytes {
                switch byte {
                case 92, 34: encoded.append(contentsOf: [92, byte])
                case 13: encoded.append(contentsOf: [92, 114])
                case 10: encoded.append(contentsOf: [92, 110])
                default: encoded.append(byte)
                }
            }
            encoded.append(34)
            return String(decoding: encoded, as: UTF8.self)
        }.joined(separator: ";")
    }
}

struct StudioSettingsSchema: Decodable {
    let version: Int
    let definitions: [StudioSettingDefinition]
}

enum StudioSettingPolicy {
    static let commonKeys = ["layer_height", "wall_loops", "sparse_infill_density", "sparse_infill_pattern", "enable_support", "support_type", "brim_type"]
    private static let profileManaged: Set<String> = [
        "printer_technology", "printer_settings_id", "printer_model", "printer_variant",
        "print_settings_id", "filament_settings_id", "filament_ids", "filament_map", "filament_volume_map", "filament_map_mode", "filament_nozzle_map", "filament_self_index",
        "nozzle_diameter", "nozzle_volume_type", "default_nozzle_volume_type", "extruder_type", "extruder_nozzle_stats", "extruder_nozzle_stats_new",
        "printer_extruder_id", "printer_extruder_variant", "print_extruder_id", "print_extruder_variant", "filament_extruder_variant"
    ]

    static func readOnlyReason(for key: String, definition: StudioSettingDefinition? = nil) -> String? {
        if profileManaged.contains(key) {
            return "Profile-managed. Use Print setup to change profiles or nozzle assignments."
        }
        if key == "post_process" { return "Not available on iPad." }
        if key.hasPrefix("printhost_") || ["print_host", "print_host_webui", "host_type"].contains(key) ||
            ["password", "apikey", "api_key", "access_code", "token", "secret"].contains(where: { key.contains($0) }) {
            return "Set up the printer in Device."
        }
        if definition?.readonly == true { return "Read-only." }
        return nil
    }

    static func title(for key: String) -> String {
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

/// One editable draft is shared by every settings presentation. Invalid text is
/// retained verbatim until the user fixes or resets that field. Reset always
/// means the value when this draft began, never a claimed inherited default.
@MainActor final class StudioSettingsDraft: ObservableObject {
    /// Immutable lifetime identity: unlike an object address this cannot be
    /// reused by a later draft after the original owner is released.
    let cacheIdentity = UUID()
    @Published private(set) var baseline: [String: String] = [:] {
        didSet {
            baselineVersion &+= 1
            // Layout depends on availability, not the accepted numeric/text
            // values. Compare dictionary keys only when baseline is replaced;
            // no Set allocation or scan is added to a view's body.
            if baseline.count != oldValue.count || oldValue.keys.contains(where: { baseline[$0] == nil }) {
                availableKeysVersion &+= 1
            }
            cachedErrors = nil
        }
    }
    @Published private(set) var values: [String: String] = [:] { didSet { valuesVersion &+= 1; cachedErrors = nil } }
    @Published private(set) var definitions: [StudioSettingDefinition] = [] { didSet { cachedErrors = nil } }
    @Published private(set) var materialEdits: [String: [Int: String]] = [:] { didSet { valuesVersion &+= 1; cachedErrors = nil } }
    @Published private(set) var indexedEdits: [String: [Int: String]] = [:] { didSet { valuesVersion &+= 1; cachedErrors = nil } }
    /// Change counters for view-side caches (the panel's filtered definitions
    /// and pages): they move only when these inputs actually change.
    private(set) var baselineVersion = 0
    /// Only additions/removals invalidate definition/page/row availability.
    /// Keep baselineVersion and valuesVersion for their existing consumers.
    private(set) var availableKeysVersion = 0
    private(set) var valuesVersion = 0
    /// Validation runs once per edit, not once per row on every redraw.
    private var cachedErrors: [String: String]?
    @Published private(set) var materialCount = 1 { didSet { cachedErrors = nil } }
    /// Validation reads it, so a change drops the cached errors.
    @Published private(set) var contextIssue: String? { didSet { cachedErrors = nil } }
    private var byKey: [String: StudioSettingDefinition] = [:]
    private var latestEffectiveValues: [String: String] = [:]
    private var latestMaterialCount = 1
    private let contextKeys = ["printer_settings_id", "print_settings_id", "filament_settings_id", "filament_ids",
                               "filament_map", "filament_volume_map", "filament_map_mode", "filament_nozzle_map", "filament_self_index", "nozzle_diameter",
                               "nozzle_volume_type", "extruder_nozzle_stats", "extruder_nozzle_stats_new", "printer_extruder_id", "printer_extruder_variant",
                               "print_extruder_id", "print_extruder_variant", "filament_extruder_variant"]

    var hasChanges: Bool { values != baseline || !materialEdits.isEmpty || !indexedEdits.isEmpty }
    /// Pending edits that can't be applied stop Slice and Print, with this
    /// reason; clean pending edits are applied first instead (nil).
    var sliceBlockMessage: String? {
        guard hasChanges else { return nil }
        let count = errors.count
        guard count > 0 else { return nil }
        return "Fix \(count) setting" + (count == 1 ? "" : "s") + " or Revert to slice"
    }
    /// The first setting that needs fixing, for "Show".
    var firstErrorKey: String? { errors.keys.sorted().first }
    private var draftKeys: [String] { Set(values.keys).union(materialEdits.keys).union(indexedEdits.keys).sorted() }
    var errors: [String: String] {
        if let cachedErrors { return cachedErrors }
        let computed = Dictionary(uniqueKeysWithValues: draftKeys.compactMap { key -> (String, String)? in
            guard isChanged(key), let error = validationError(for: key) else { return nil }
            return (key, error)
        })
        cachedErrors = computed
        return computed
    }
    var changedValues: [String: String] {
        Dictionary(uniqueKeysWithValues: draftKeys.compactMap { key -> (String, String)? in
            guard isChanged(key), let value = values[key] else { return nil }
            if let edits = materialEdits[key], !edits.isEmpty {
                // Keep invalid raw text separate from serialized material
                // values. The sentinel must also fail the option's own codec:
                // an ordinary numeric sentinel would be valid string content.
                guard validationError(for: key) == nil,
                      let element = byKey[key]?.scalarElementDefinition,
                      var components = materialElements(for: key) else {
                    return (key, invalidMaterialValue(for: key))
                }
                for (index, raw) in edits { components[index] = normalized(raw, for: element) }
                return (key, serializedMaterialElements(components, for: key) ?? invalidMaterialValue(for: key))
            }
            if let edits = indexedEdits[key], !edits.isEmpty {
                // Raw scalar input (including a decimal comma) must never be
                // joined into the vector before every edited cell validates.
                guard validationError(for: key) == nil,
                      let element = byKey[key]?.indexedElementDefinition(at: 0),
                      var components = indexedElements(for: key) else {
                    return (key, "__invalid_indexed_draft__")
                }
                for (index, raw) in edits { components[index] = normalized(raw, for: element) }
                return (key, components.joined(separator: ","))
            }
            // Keep an invalid field in the batch so bypassing UI validation
            // cannot silently apply only the valid part of a requested edit.
            return (key, validationError(for: key) == nil ? normalized(value, for: byKey[key]) : value)
        })
    }

    /// Re-entering the panel refreshes a clean draft, while a pending draft
    /// survives panel resizing, search, category changes, and sheet recreation.
    func begin(values effectiveValues: [String: String], definitions: [StudioSettingDefinition], materialCount: Int = 1) {
        // Runs each time the sidebar appears: every published write (even of
        // an equal value) redraws the sidebar's whole observer tree.
        if self.definitions != definitions {
            self.definitions = definitions
            byKey = Dictionary(definitions.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        } else { cachedErrors = nil }
        latestEffectiveValues = effectiveValues
        latestMaterialCount = materialCount
        if !hasChanges { accept(values: effectiveValues, materialCount: materialCount) }
        else {
            let changedContext = materialCount != self.materialCount || contextKeys.contains { baseline[$0] != effectiveValues[$0] }
                || indexedEdits.keys.contains { baseline[$0] != effectiveValues[$0] }
                || materialEdits.keys.contains { baseline[$0] != effectiveValues[$0] }
            contextIssue = changedContext ? "Print setup changed while these edits were pending. Discard the draft to load the current profiles and filaments." : nil
        }
    }

    /// An immutable receipt candidate, captured before awaiting the native core.
    /// Only a successful native settings command may acknowledge these values.
    struct Submission {
        let changedValues: [String: String]
        fileprivate let baseline: [String: String]
        fileprivate let values: [String: String]
        fileprivate let materialEdits: [String: [Int: String]]
        let indexedEdits: [String: [Int: String]]
        fileprivate let materialCount: Int
    }

    func prepareSubmission() -> Submission? {
        guard hasChanges, errors.isEmpty else { return nil }
        return Submission(changedValues: changedValues, baseline: baseline, values: values,
                          materialEdits: materialEdits, indexedEdits: indexedEdits, materialCount: materialCount)
    }

    /// Recheck after waiting for the serial action lane. A profile change or
    /// another saved vector must not be overwritten by an older submission.
    func canApply(_ submission: Submission, values effectiveValues: [String: String], materialCount: Int) -> Bool {
        baseline == submission.baseline && contextIssue == nil
            && materialCount == submission.materialCount
            && contextKeys.allSatisfy({ effectiveValues[$0] == submission.baseline[$0] })
            && submission.changedValues.keys.allSatisfy({ effectiveValues[$0] == submission.baseline[$0] })
    }

    /// Runs before the model publishes its accepted values, so Sidebar.begin
    /// cannot mistake our own saved vector for an external edit. A newer raw
    /// edit (including reverting a submitted cell) remains pending against the
    /// accepted baseline; no completion-time blanket accept is needed.
    func acknowledge(_ submission: Submission, values effectiveValues: [String: String]) {
        let expected = submission.baseline.merging(submission.changedValues, uniquingKeysWith: { _, new in new })
        let vectorKeys = Set(submission.indexedEdits.keys).union(indexedEdits.keys)
            .union(submission.materialEdits.keys).union(materialEdits.keys)
        guard baseline == submission.baseline, contextIssue == nil,
              materialCount == submission.materialCount, latestMaterialCount == submission.materialCount,
              contextKeys.allSatisfy({ effectiveValues[$0] == expected[$0] }),
              vectorKeys.allSatisfy({ effectiveValues[$0] == expected[$0] }),
              submission.changedValues.allSatisfy({ effectiveValues[$0.key] == $0.value }) else { return }

        var nextValues = effectiveValues
        var nextMaterialEdits = materialEdits
        var nextIndexedEdits = indexedEdits
        // Preserve whole-value changes made after submission, including keys
        // first edited while the native request was in flight.
        for key in Set(values.keys).union(submission.values.keys) where values[key] != submission.values[key] {
            nextValues[key] = values[key]
        }
        func remainingEdits(_ current: [Int: String], submitted: [Int: String], original: [String]) -> [Int: String] {
            var remaining: [Int: String] = [:]
            for index in Set(current.keys).union(submitted.keys) where current[index] != submitted[index] {
                if let raw = current[index] { remaining[index] = raw }
                else if original.indices.contains(index) { remaining[index] = original[index] }
            }
            return remaining
        }
        for key in Set(submission.materialEdits.keys).union(materialEdits.keys) where values[key] == submission.values[key] {
            let remaining = remainingEdits(materialEdits[key] ?? [:], submitted: submission.materialEdits[key] ?? [:],
                                           original: materialElements(submission.values[key] ?? "", for: key) ?? [])
            nextMaterialEdits[key] = remaining.isEmpty ? nil : remaining
        }
        for key in Set(submission.indexedEdits.keys).union(indexedEdits.keys) where values[key] == submission.values[key] {
            let original = (submission.values[key] ?? "").split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let remaining = remainingEdits(indexedEdits[key] ?? [:], submitted: submission.indexedEdits[key] ?? [:], original: original)
            nextIndexedEdits[key] = remaining.isEmpty ? nil : remaining
        }
        baseline = effectiveValues
        values = nextValues
        materialEdits = nextMaterialEdits
        indexedEdits = nextIndexedEdits
        contextIssue = nil
        latestEffectiveValues = effectiveValues
        latestMaterialCount = materialCount
    }

    func value(for key: String) -> String { values[key] ?? "" }
    func definition(for key: String) -> StudioSettingDefinition? { byKey[key] }
    func isChanged(_ key: String) -> Bool {
        values[key] != baseline[key] || !(materialEdits[key]?.isEmpty ?? true) || !(indexedEdits[key]?.isEmpty ?? true)
    }
    func readOnlyReason(for key: String) -> String? { StudioSettingPolicy.readOnlyReason(for: key, definition: byKey[key]) }
    func setValue(_ value: String, for key: String) {
        guard values[key] != value || materialEdits[key] != nil || indexedEdits[key] != nil else { return }
        materialEdits.removeValue(forKey: key)
        indexedEdits.removeValue(forKey: key)
        values[key] = value
    }

    func materialValue(for key: String, index: Int) -> String {
        if let pending = materialEdits[key]?[index] { return pending }
        guard let components = materialElements(for: key), components.indices.contains(index) else { return "" }
        return components[index]
    }

    func firstInvalidMaterialIndex(for key: String) -> Int? {
        guard materialEditingIssue(for: key) == nil,
              let scalar = byKey[key]?.scalarElementDefinition,
              let edits = materialEdits[key] else { return nil }
        return edits.keys.sorted().first { index in
            index >= 0 && index < materialCount && validationError(for: edits[index]!, definition: scalar) != nil
        }
    }

    func isMaterialChanged(for key: String, index: Int) -> Bool {
        guard let original = baseline[key], let components = materialElements(original, for: key) else { return false }
        guard components.indices.contains(index) else { return materialEdits[key]?[index] != nil }
        return materialValue(for: key, index: index) != components[index]
    }

    func resetMaterial(for key: String, index: Int) {
        if let original = baseline[key], let originalComponents = materialElements(original, for: key),
           var components = materialElements(for: key), components.count == originalComponents.count,
           components.indices.contains(index) {
            components[index] = originalComponents[index]
            if components == originalComponents { values[key] = original }
            else if let serialized = serializedMaterialElements(components, for: key) { values[key] = serialized }
        }
        materialEdits[key]?.removeValue(forKey: index)
        if materialEdits[key]?.isEmpty == true { materialEdits.removeValue(forKey: key) }
        if !hasChanges, contextIssue != nil { discardChanges() }
    }

    func setMaterialValue(_ raw: String, for key: String, index: Int) {
        guard byKey[key]?.scalarElementDefinition != nil, values[key] != nil,
              index >= 0, index < materialCount else { return }
        let components = materialElements(for: key)
        var edits = materialEdits[key] ?? [:]
        if let components, components.indices.contains(index), raw == components[index] { edits.removeValue(forKey: index) }
        else { edits[index] = raw }
        if edits.isEmpty { materialEdits.removeValue(forKey: key) }
        else { materialEdits[key] = edits }
    }

    func materialEditingIssue(for key: String) -> String? {
        if let contextIssue { return contextIssue }
        guard byKey[key]?.scalarElementDefinition != nil else { return "Can't edit this one here." }
        guard let components = materialElements(for: key), materialCount > 0, components.count == materialCount else {
            return "This value does not contain one entry per selected filament. Review Print setup before editing it."
        }
        if byKey[key]?.isMaterialTextVector != true,
           components.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return "This value contains an empty filament entry. Review Print setup before editing it."
        }
        return nil
    }

    func indexedValue(for key: String, index: Int) -> String {
        if let pending = indexedEdits[key]?[index] { return pending }
        guard let components = indexedElements(for: key), components.indices.contains(index) else { return "" }
        return components[index]
    }

    func setIndexedValue(_ raw: String, for key: String, index: Int) {
        guard byKey[key]?.indexedElementDefinition(at: 0) != nil, values[key] != nil else { return }
        let components = indexedElements(for: key)
        var edits = indexedEdits[key] ?? [:]
        if let components, components.indices.contains(index), raw == components[index] { edits.removeValue(forKey: index) }
        else { edits[index] = raw }
        if edits.isEmpty { indexedEdits.removeValue(forKey: key) }
        else { indexedEdits[key] = edits }
    }

    func isIndexedChanged(for key: String, index: Int) -> Bool {
        guard byKey[key]?.indexedElementDefinition(at: 0) != nil, let original = baseline[key] else { return false }
        let components = original.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard components.indices.contains(index) else { return indexedEdits[key]?[index] != nil }
        return indexedValue(for: key, index: index) != components[index]
    }

    func resetIndexed(for key: String, index: Int) {
        if let original = baseline[key], var components = indexedElements(for: key) {
            let originalComponents = original.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            if components.count == originalComponents.count, components.indices.contains(index) {
                components[index] = originalComponents[index]
                values[key] = components.joined(separator: ",")
            }
        }
        indexedEdits[key]?.removeValue(forKey: index)
        if indexedEdits[key]?.isEmpty == true { indexedEdits.removeValue(forKey: key) }
        if !hasChanges, contextIssue != nil { discardChanges() }
    }

    func indexedEditingIssue(for key: String, index: Int? = nil) -> String? {
        if let contextIssue { return contextIssue }
        guard byKey[key]?.indexedElementDefinition(at: 0) != nil else { return "Can't edit this one here." }
        guard let original = baseline[key], let components = indexedElements(for: key),
              components.count == original.split(separator: ",", omittingEmptySubsequences: false).count else {
            return "The number of entries changed. Reset this setting before editing individual entries."
        }
        if components.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return "One entry is empty. Fix it in the text view."
        }
        if let index, !components.indices.contains(index) { return "Entry \(index + 1) is not available in this value." }
        return nil
    }

    func firstInvalidIndexedIndex(for key: String) -> Int? {
        guard let scalar = byKey[key]?.indexedElementDefinition(at: 0), let edits = indexedEdits[key] else { return nil }
        return edits.keys.sorted().first { index in
            indexedEditingIssue(for: key, index: index) != nil || indexedValidationError(for: edits[index]!, definition: scalar) != nil
        }
    }

    func reset(key: String) {
        materialEdits.removeValue(forKey: key)
        indexedEdits.removeValue(forKey: key)
        values[key] = baseline[key]
        if !hasChanges, contextIssue != nil { discardChanges() }
    }
    func discardChanges() { accept(values: latestEffectiveValues, materialCount: latestMaterialCount) }
    /// Takes the applied values of `keys` (a preset reset done outside this
    /// draft) while other pending edits stay as they are.
    func adoptApplied(_ effectiveValues: [String: String], keys: [String]) {
        for key in keys {
            materialEdits.removeValue(forKey: key)
            indexedEdits.removeValue(forKey: key)
            baseline[key] = effectiveValues[key]
            values[key] = effectiveValues[key]
        }
        latestEffectiveValues = effectiveValues
    }
    func accept(values effectiveValues: [String: String], materialCount: Int? = nil) {
        if baseline != effectiveValues { baseline = effectiveValues }
        if values != effectiveValues { values = effectiveValues }
        if !materialEdits.isEmpty { materialEdits = [:] }
        if !indexedEdits.isEmpty { indexedEdits = [:] }
        if contextIssue != nil { contextIssue = nil }
        if let materialCount, self.materialCount != materialCount { self.materialCount = materialCount }
        latestEffectiveValues = effectiveValues; latestMaterialCount = self.materialCount
    }

    func validationError(for key: String) -> String? {
        guard isChanged(key), let raw = values[key] else { return nil }
        if let contextIssue { return contextIssue }
        if let reason = readOnlyReason(for: key) { return reason }
        guard let definition = byKey[key] else { return nil }
        if let edits = materialEdits[key], !edits.isEmpty {
            if let issue = materialEditingIssue(for: key) { return issue }
            guard let scalar = definition.scalarElementDefinition else { return "Can't edit this one here." }
            for index in edits.keys.sorted() {
                guard index >= 0 && index < materialCount else { return "The edited filament is no longer available." }
                if let issue = validationError(for: edits[index]!, definition: scalar) { return "Filament \(index + 1): \(issue)" }
            }
            if definition.isMaterialTextVector, var components = materialElements(for: key) {
                for (index, raw) in edits { components[index] = raw }
                if serializedMaterialElements(components, for: key) == nil {
                    return "This text cannot be saved by the current profile format. Remove unspaced semicolons."
                }
            }
            return nil
        }
        if let edits = indexedEdits[key], !edits.isEmpty {
            if let issue = indexedEditingIssue(for: key) { return issue }
            guard let scalar = definition.indexedElementDefinition(at: 0) else { return "Can't edit this one here." }
            for index in edits.keys.sorted() {
                if let issue = indexedEditingIssue(for: key, index: index) { return issue }
                if let issue = indexedValidationError(for: edits[index]!, definition: scalar) { return "Entry \(index + 1): \(issue)" }
            }
            return nil
        }
        return validationError(for: raw, definition: definition)
    }

    private func materialElements(for key: String) -> [String]? {
        guard let raw = values[key] else { return nil }
        return materialElements(raw, for: key)
    }

    private func materialElements(_ raw: String, for key: String) -> [String]? {
        guard let definition = byKey[key], definition.scalarElementDefinition != nil else { return nil }
        if definition.isMaterialTextVector { return StudioSettingStringVectorCodec.decode(raw) }
        return raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    }

    private func serializedMaterialElements(_ components: [String], for key: String) -> String? {
        guard byKey[key]?.isMaterialTextVector == true else { return components.joined(separator: ",") }
        let serialized = StudioSettingStringVectorCodec.encode(components)
        // The pinned upstream serializer does not quote a semicolon on its
        // own. Refuse any value it cannot preserve through a save/reopen.
        return StudioSettingStringVectorCodec.decode(serialized) == components ? serialized : nil
    }

    private func invalidMaterialValue(for key: String) -> String {
        byKey[key]?.isMaterialTextVector == true ? "\"__invalid_material_draft__" : "__invalid_material_draft__"
    }

    private func indexedElements(for key: String) -> [String]? {
        guard byKey[key]?.indexedElementDefinition(at: 0) != nil, let raw = values[key] else { return nil }
        return raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    }

    private func indexedValidationError(for raw: String, definition: StudioSettingDefinition) -> String? {
        if let issue = validationError(for: raw, definition: definition) { return issue }
        let token = normalized(raw, for: definition)
        // Even an enum without advertised choices must remain exactly one
        // nonempty array token. Decimal commas have already normalized above.
        return token.isEmpty || token.contains(",") ? "Enter one value for this entry." : nil
    }

    private func validationError(for raw: String, definition: StudioSettingDefinition) -> String? {
        Self.validationMessage(for: raw, definition: definition)
    }

    /// The message for `raw` as a value of `definition`, nil when it is valid.
    /// Used by the draft and by editors that keep their own text (an object's
    /// own settings in the sidebar).
    nonisolated static func validationMessage(for raw: String, definition: StudioSettingDefinition) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if definition.nullable && text == "nil" { return nil }
        switch definition.type {
        case "string" where definition.perMaterial && ["filament_type", "filament_vendor"].contains(definition.key):
            return StudioSettingStringVectorCodec.decode(StudioSettingStringVectorCodec.encode([raw])) == [raw]
                ? nil : "This text cannot be saved by the current profile format. Remove unspaced semicolons."
        case "bool":
            return ["0", "1", "true", "false"].contains(text.lowercased()) ? nil : "Choose on or off."
        case "enum":
            guard !definition.enumChoices.isEmpty else { return nil }
            return definition.enumChoices.contains { $0.value == text } ? nil : "Choose one of the available values."
        case "float", "int", "percent", "float_or_percent":
            guard let number = numericValue(text, type: definition.type) else {
                return definition.type == "int" ? "Enter a whole number." : "Enter a finite number."
            }
            if let minimum = definition.minimum, number < minimum { return "Enter a value of at least \(formatted(minimum))." }
            if let maximum = definition.maximum, number > maximum { return "Enter a value no greater than \(formatted(maximum))." }
            return nil
        default:
            // Other string, vector and geometry serialization remains
            // authoritative in the engine.
            return nil
        }
    }

    private func numericValue(_ text: String, type: String) -> Double? { Self.numericValue(text, type: type) }

    nonisolated static func numericValue(_ text: String, type: String) -> Double? {
        if type == "int" { return Int64(text).map(Double.init) }
        var numeric = text
        if ["percent", "float_or_percent"].contains(type), numeric.hasSuffix("%") { numeric.removeLast() }
        // Accept a decimal comma in a scalar field, then send an unambiguous
        // period to the engine. Vector commas are never transformed.
        if numeric.contains(","), !numeric.contains("."), numeric.filter({ $0 == "," }).count == 1 {
            numeric = numeric.replacingOccurrences(of: ",", with: ".")
        }
        guard let number = Double(numeric.trimmingCharacters(in: .whitespaces)), number.isFinite else { return nil }
        return number
    }

    private func normalized(_ raw: String, for definition: StudioSettingDefinition?) -> String {
        guard let definition else { return raw }
        if definition.type == "string" { return raw }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if definition.nullable && text == "nil" { return text }
        if definition.type == "bool" { return ["1", "true"].contains(text.lowercased()) ? "1" : "0" }
        if definition.type == "enum" { return text }
        if definition.type == "int", let integer = Int64(text) { return String(integer) }
        guard definition.isNumeric, let number = numericValue(text, type: definition.type) else { return raw }
        let suffix = definition.type == "percent" || (definition.type == "float_or_percent" && text.hasSuffix("%")) ? "%" : ""
        return formatted(number) + suffix
    }

    private func formatted(_ number: Double) -> String { Self.formatted(number) }

    nonisolated static func formatted(_ number: Double) -> String {
        if number == 0 { return "0" }
        let value = String(number)
        return value.hasSuffix(".0") ? String(value.dropLast(2)) : value
    }
}

enum StudioSettingsUpdateResult: Equatable {
    case committed(recoverySaved: Bool, warning: String?)
    case notApplied(message: String)

    var didCommit: Bool {
        if case .committed = self { return true }
        return false
    }
}

/// The sidebar applies an edit by itself, as the desktop does: after a field
/// ends, a menu pick, a switch flip or a −/+ tap it waits `delay` with no
/// further edit, then commits once if nothing needs fixing. A burst of edits
/// is one commit, so one undo step. It waits while the project is busy.
@MainActor final class StudioSettingsAutoCommit: ObservableObject {
    let delay: Duration
    let busyPoll: Duration
    /// False while another presentation (the full sheet) owns the shared draft.
    var enabled = true
    private var pending: Task<Void, Never>?
    private(set) var commitCount = 0

    init(delay: Duration = .milliseconds(800), busyPoll: Duration = .milliseconds(200)) {
        self.delay = delay
        self.busyPoll = busyPoll
    }

    var isWaiting: Bool { pending != nil }

    /// Restarts the wait. `canCommit` is read when the wait ends (no edits
    /// with errors are ever committed); `commit` runs at most once per burst.
    func schedule(settleFor interval: Duration? = nil,
                  canCommit: @escaping @MainActor () -> Bool, isBusy: @escaping @MainActor () -> Bool,
                  commit: @escaping @MainActor () async -> Void) {
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: interval ?? self.delay) } catch { return }
            while isBusy() {
                do { try await Task.sleep(for: self.busyPoll) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self.pending = nil
            guard self.enabled, canCommit() else { return }
            self.commitCount += 1
            await commit()
        }
    }

    func cancel() { pending?.cancel(); pending = nil }
}

/// Orange "modified" marks come from the preset difference (the applied
/// project against its presets), never from a pending draft.
enum StudioSettingsPresetMarks {
    /// Whether the row for `key` differs from its preset. `filament` is the
    /// 0-based project filament for a per-filament row.
    static func isModified(_ key: String, filament: Int?, in difference: StudioPresetDifference) -> Bool {
        if let filament {
            return difference.filaments.indices.contains(filament) && difference.filaments[filament].contains(key)
        }
        return difference.process.contains(key) || difference.printer.contains(key)
    }

    /// Whether any option of `page` differs from its preset.
    static func isModified(_ page: StudioDesktopSettingsLayout.Page, filament: Int?, in difference: StudioPresetDifference) -> Bool {
        guard !difference.isEmpty else { return false }
        // Process and printer keys count on every page; filament keys count
        // for the filament being edited.
        return page.groups.contains { group in
            group.rows.contains { row in
                row.options.contains { option in
                    isModified(option.key, filament: nil, in: difference)
                        || (filament.map { index in isModified(option.key, filament: index, in: difference) } ?? false)
                }
            }
        }
    }
}

/// Which desktop rows show for the Advanced switch (desktop Simple/Advanced):
/// "expert" rows never show; with Advanced off only "simple" rows show.
enum StudioSettingsPageFilter {
    static func rowVisible(_ row: StudioDesktopSettingsLayout.Row, advanced: Bool) -> Bool {
        row.mode != "expert" && (advanced || row.mode == "simple")
    }

    /// Pages that still have a visible row; a page that would say
    /// "No Results" is dropped (backlog §7).
    static func pages(_ pages: [StudioDesktopSettingsLayout.Page], advanced: Bool) -> [StudioDesktopSettingsLayout.Page] {
        pages.filter { page in page.groups.contains { $0.rows.contains { rowVisible($0, advanced: advanced) } } }
    }
}
