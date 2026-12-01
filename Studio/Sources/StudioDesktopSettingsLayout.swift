import Foundation

/// Presentation order comes from the pinned desktop Tab.cpp. Values, validation,
/// ranges and serialization continue to come from the live C++ schema.
struct StudioDesktopSettingsLayout: Decodable {
    struct Option: Decodable, Identifiable {
        let key: String
        let index: String?
        let label: String
        let unit: String
        var id: String { key + ":" + (index ?? "") }
    }
    struct Row: Decodable, Identifiable {
        var id: String
        let label: String
        var options: [Option]
        let mode: String
        let subline: Bool
        let fallback: Bool
        /// The generator's row kind: "ams_timing", "dynamic_choice", "machine_limit", or nil.
        var kind: String? = nil
    }
    struct Group: Decodable, Identifiable {
        var id: String
        let title: String
        var rows: [Row]
        var scope: String = ""
        var pageTitle: String = ""
        var extruderIndex: Int? = nil
        enum CodingKeys: String, CodingKey { case id, title, rows }
    }
    struct Page: Decodable, Identifiable {
        var id: String
        let scope: String
        var title: String
        let order: Int
        var groups: [Group]
        let fallback: Bool
        let repeatKind: String?
        var extruderIndex: Int?
        enum CodingKeys: String, CodingKey {
            case id, scope, title, order, groups, fallback
            case repeatKind = "repeat"
        }
    }
    let version: Int
    let pages: [Page]
    let extruderTitlesByPrinterModel: [String: [String]]
    enum CodingKeys: String, CodingKey {
        case version, pages
        case extruderTitlesByPrinterModel = "extruder_titles_by_printer_model"
    }

    static let bundled: StudioDesktopSettingsLayout? = {
        guard let url = Bundle.main.url(forResource: "DesktopSettingsLayout", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let layout = try? JSONDecoder().decode(Self.self, from: data), layout.version == 1 else { return nil }
        return layout
    }()

    /// TabPrintPart::build/toggle_options, pinned Tab.cpp:4333–4374. The
    /// global manifest records these as fallback; only the modifier tab adds
    /// them to Others, in this order. Global/object/part/range tabs omit them.
    static let modifierKeys = ["periodic_modifier", "periodic_modifier_skip_layers", "periodic_modifier_apply_layers", "modifier_ignore_infill"]
    static func modifierOptionVisible(_ key: String, isModifier: Bool, periodic: String, searching: Bool = false) -> Bool {
        guard modifierKeys.contains(key) else { return true }
        guard isModifier else { return false }
        // Like the existing panel's other conditional rows, search can reveal
        // a retained invalid draft; applicability still cannot cross scopes.
        return !["periodic_modifier_skip_layers", "periodic_modifier_apply_layers"].contains(key) || periodic == "1" || searching
    }

    /// Desktop TabPrinter::toggle_ams_filament_time_options: the AMS load/unload rows show only for
    /// AMS types the printer preset times (Bambu's bundled printers list none but the A2L), with
    /// "Default AMS type" above them; otherwise the plain filament load/unload rows show instead.
    static func amsTimingRowVisible(_ row: Row, value: (String) -> String?) -> Bool {
        row.options.contains { (Double(value($0.key) ?? "") ?? 0) > 0 }
    }
    static let plainLoadTimeKeys: Set<String> = ["machine_load_filament_time", "machine_unload_filament_time"]
    /// Desktop's read-only "Default AMS type" names (AmsTimeType; -1 and unknown: none).
    static func amsTypeName(_ raw: String) -> String {
        switch Int(raw) { case 1: "AMS"; case 2: "AMS Lite"; case 3: "AMS 2 Pro/AMS HT"; default: "None" }
    }

    func pages(scope: StudioSettingsScope, availableKeys: Set<String>, nozzleCount: Int, printerModel: String,
               isModifier: Bool = false, value: (String) -> String? = { _ in nil }) -> [Page] {
        let amsShown = pages.contains { page in
            page.groups.contains { $0.rows.contains { $0.kind == "ams_timing" && Self.amsTimingRowVisible($0, value: value) } }
        }
        let modifierRows = Self.modifierKeys.compactMap { key -> Row? in
            guard isModifier, let source = pages.filter({ $0.scope == "process" }).flatMap(\.groups).flatMap(\.rows)
                .first(where: { $0.options.contains(where: { $0.key == key }) }) else { return nil }
            return Row(id: "process.others.modifier-cycle." + key, label: source.label,
                options: source.options.filter { $0.key == key }, mode: source.mode, subline: false, fallback: false)
        }
        return pages.filter { scope == .all || $0.scope == scope.rawValue }.flatMap { template -> [Page] in
            var page = template
            page.groups = page.groups.map { original in
                var group = original
                group.rows = group.rows.compactMap { original in
                    var row = original
                    row.options = row.options.filter { !Self.modifierKeys.contains($0.key) }
                    return row.options.isEmpty ? nil : row
                }
                return group
            }
            if page.scope == "process", page.title == "Others", !page.fallback, !modifierRows.isEmpty {
                page.groups.append(Group(id: "process.others.modifier-cycle", title: "Modifier cycle", rows: modifierRows))
            }
            page.groups = page.groups.compactMap { group in
                var group = group
                group.scope = page.scope
                group.pageTitle = page.title
                group.rows = group.rows.compactMap { row in
                    var row = row
                    if row.kind == "ams_timing" && !Self.amsTimingRowVisible(row, value: value) { return nil }
                    if row.kind == "dynamic_choice" && row.options.contains(where: { $0.key == "default_ams_type" }) && !amsShown { return nil }
                    row.options = row.options.filter { availableKeys.contains($0.key) && !(amsShown && Self.plainLoadTimeKeys.contains($0.key)) }
                    return row.options.isEmpty ? nil : row
                }
                return group.rows.isEmpty ? nil : group
            }
            guard !page.groups.isEmpty else { return [] }
            if page.repeatKind == "extruder" {
                return (0..<max(1, nozzleCount)).map { index in
                    var instance = page
                    instance.id += ".\(index)"
                    instance.extruderIndex = index
                    let labels = extruderTitlesByPrinterModel[printerModel] ?? []
                    instance.title = labels.indices.contains(index) ? labels[index] : "Extruder \(index + 1)"
                    instance.groups = instance.groups.map { group in
                        var group = group
                        group.id += ".\(index)"
                        group.extruderIndex = index
                        group.pageTitle = instance.title
                        group.rows = group.rows.map { row in
                            var row = row; row.id += ".\(index)"; return row
                        }
                        return group
                    }
                    return instance
                }
            }
            return [page]
        }
    }
}

extension StudioDesktopSettingsLayout.Group {
    /// The desktop source misspells one section title. It is corrected where it is read, for
    /// display and search; ids keep the source's spelling, so nothing that refers to the group changes.
    static let titleSpelling = ["Bed adhension": "Bed adhesion"]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let title = try values.decode(String.self, forKey: .title)
        self.init(id: try values.decode(String.self, forKey: .id), title: Self.titleSpelling[title] ?? title,
                  rows: try values.decode([StudioDesktopSettingsLayout.Row].self, forKey: .rows))
    }
}
