import Foundation

/// H2C nozzle grouping, ported from the desktop's FilamentGroupPopup (the
/// mode), FilamentMapManualPanel (Left / Right columns, the right column split
/// by hotend type) and PartPlate::check_filament_printable (the limits).
///
/// These are slicing choices only. Nothing here talks to a printer: the
/// printer's rack and AMS reports are read, never written.
enum StudioNozzleGrouping {
    /// Logical extruders as the project stores them (`filament_map`).
    static let left = 1, right = 2

    // MARK: - Inputs

    /// A hotend the printer reports (toolhead or Vortek rack), reduced to what
    /// slicing can use.
    struct Hotend: Equatable, Sendable {
        /// "Toolhead", "Rack 1" … "Rack 6".
        let position: String
        /// NozzleVolumeType (0 Standard, 1 High Flow, 3 TPU High Flow, 5 E3D High Flow); nil unknown.
        let flow: Int?
        let diameter: Double?
        /// "Hardened Steel", "Stainless Steel" or "Tungsten Carbide"; nil unknown.
        let material: String?
    }

    /// Everything the rules read. Built from the model and the device store.
    struct Context {
        var selection: ProfileSelection
        /// The active plate's effective settings (routing included).
        var settings: [String: String]
        var catalog: ProfileCatalogState
        /// Right-nozzle hotends the connected printer reports (toolhead and
        /// rack); nil when no H2C report is available.
        var rightHotends: [Hotend]? = nil
        /// The left toolhead hotend the printer reports.
        var leftHotend: Hotend? = nil
        var rules: Rules = .bundled

        var printer: StudioPreset? { catalog.printers.first { $0.name == selection.printer } }
        var nozzleCount: Int { max(1, printer?.nozzleCount ?? selection.nozzleConfiguration.count) }
        func preset(_ index: Int) -> StudioPreset? {
            guard selection.filaments.indices.contains(index) else { return nil }
            return catalog.filaments.first { $0.name == selection.filaments[index] }
        }
    }

    /// Bambu's nozzle data files (resources/info): hardness by nozzle type and
    /// filaments a nozzle size and flow can't print.
    struct Rules: Sendable {
        var hardness: [String: Int]
        /// flow label -> diameter text ("0.4") -> filament aliases.
        var incompatible: [String: [String: [String]]]

        static let fallbackHardness = ["hardened_steel": 55, "stainless_steel": 20, "tungsten_carbide": 85, "brass": 2, "E3D": 55, "undefine": 0]

        static let bundled: Rules = {
            let info = Bundle.main.resourceURL?.appendingPathComponent("CoreResources/info")
            func object(_ name: String) -> [String: Any]? {
                guard let url = info?.appendingPathComponent(name), let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            let hardness = (object("nozzle_info.json")?["nozzle_hrc"] as? [String: Int]) ?? fallbackHardness
            let incompatible = (object("nozzle_incompatibles.json")?["incompatible_nozzles"] as? [String: [String: [String]]]) ?? [:]
            return Rules(hardness: hardness, incompatible: incompatible)
        }()

        func hardness(nozzleType: String) -> Int? { hardness[nozzleType] }
        func cannotPrint(alias: String, flow: Int, diameter: Double) -> Bool {
            guard !alias.isEmpty else { return false }
            return incompatible[StudioNozzleFlow.label(flow)]?[String(format: "%g", diameter)]?.contains(alias) == true
        }
    }

    /// Project-side counts for directly attached X2D units, in left/right order.
    /// Slot assignment still happens on the printer using its real inventory.
    struct X2DUSBAMS: Equatable, Sendable {
        enum Declaration: Equatable, Sendable { case unknown, declared, invalid }
        private(set) var declaration: Declaration = .unknown
        var singleSlot = [0, 0]
        var fourSlot = [0, 0]
        var commandValue: [String: [Int]] { ["single_slot": singleSlot, "four_slot": fourSlot] }

        init(serialized: String?) {
            guard let serialized, !serialized.isEmpty else { return }
            declaration = .invalid
            guard let rows = StudioSettingStringVectorCodec.decode(serialized), rows.count == 2 else { return }
            if rows.allSatisfy(\.isEmpty) { declaration = .unknown; return }
            var singles = [0, 0], fours = [0, 0]
            for (side, row) in rows.enumerated() {
                let parts = row.split(separator: "|", omittingEmptySubsequences: false)
                guard parts.count == 2, parts[0].utf8.count == 3, parts[1].utf8.count == 3,
                      parts[0].hasPrefix("1#"), parts[1].hasPrefix("4#"),
                      let single = Int(parts[0].dropFirst(2)), (0...8).contains(single),
                      let four = Int(parts[1].dropFirst(2)), (0...4).contains(four) else { return }
                singles[side] = single
                fours[side] = four
            }
            guard singles.reduce(0, +) <= 8, fours.reduce(0, +) <= 4 else { return }
            declaration = .declared
            singleSlot = singles
            fourSlot = fours
        }

        var summary: String {
            switch declaration {
            case .unknown: return "AMS setup unspecified"
            case .invalid: return "Review both AMS connections"
            case .declared:
                func units(_ index: Int) -> String {
                    var parts: [String] = []
                    if fourSlot[index] > 0 { parts.append("\(fourSlot[index]) × 4-slot AMS") }
                    if singleSlot[index] > 0 { parts.append("\(singleSlot[index]) × AMS HT") }
                    return parts.isEmpty ? "no AMS declared" : parts.joined(separator: ", ")
                }
                return "Left · \(units(0))\nRight · \(units(1))"
            }
        }

        func hasAMS(on side: Int) -> Bool {
            singleSlot.indices.contains(side - 1) && (singleSlot[side - 1] > 0 || fourSlot[side - 1] > 0)
        }
    }

    static func supportsX2DUSBAMS(_ context: Context) -> Bool {
        context.printer?.printerModel == "Bambu Lab X2D" && context.nozzleCount == 2 &&
            directX2DAMS(context.settings)
    }

    static func directX2DAMS(_ settings: [String: String]) -> Bool {
        !["has_filament_switcher", "enable_filament_dynamic_map"].contains {
            ["1", "true"].contains(settings[$0]?.lowercased() ?? "")
        }
    }

    static func routingForX2DUSBAMS(on side: Int?, setup: X2DUSBAMS, context: Context) throws -> ProfileSelection {
        guard supportsX2DUSBAMS(context) else {
            throw StudioProblem.message("Use AMS for USB with an X2D that has AMS units connected directly to its hotends.")
        }
        guard setup.declaration != .invalid else {
            throw StudioProblem.message("Review the AMS counts for both hotends before applying this setup.")
        }
        guard let side else { return context.selection }
        guard setup.hasAMS(on: side) else {
            throw StudioProblem.message("Add an AMS to the hotend you want to use.")
        }
        var proposed = switching(to: .custom, context: context)
        var customContext = context
        customContext.selection = proposed
        for index in proposed.filaments.indices {
            guard let flow = flow(for: index, on: side, context: customContext) else {
                throw StudioProblem.message(blockedMove(index, to: side, context: customContext) ??
                    "Filament \(index + 1) is incompatible with that hotend.")
            }
            proposed.filamentMap[index] = side
            proposed.filamentVolumeMap[index] = flow
        }
        return proposed
    }

    // MARK: - Filaments in columns

    struct Filament: Identifiable, Equatable {
        let index: Int
        var id: Int { index }
        var number: Int { index + 1 }
        let name: String
        let type: String
        let color: String
        /// Logical extruder (1 left, 2 right).
        var side: Int
        /// NozzleVolumeType it prints with.
        var flow: Int
    }

    /// The project's filaments with the side each prints on. `actualSides`
    /// (from an estimate) replaces the seeds of an automatic mode; 0 keeps the seed.
    static func filaments(_ context: Context, actualSides: [Int]? = nil) -> [Filament] {
        let colors = StudioMaterialColors(serialized: context.settings["filament_colour"])
        let types = strings(context.settings["filament_type"])
        return context.selection.filaments.indices.map { index in
            var side = context.selection.filamentMap.indices.contains(index) ? context.selection.filamentMap[index] : left
            if context.selection.filamentMapMode.isAutomatic, let actualSides, actualSides.indices.contains(index), actualSides[index] > 0 {
                side = actualSides[index]
            }
            let preset = context.preset(index)
            let rgba = colors.value(at: index).rgba
            let hex = String(format: "#%02X%02X%02X", Int((rgba.x * 255).rounded()), Int((rgba.y * 255).rounded()), Int((rgba.z * 255).rounded()))
            return Filament(index: index, name: preset?.displayName ?? context.selection.filaments[index],
                            type: types.indices.contains(index) ? types[index] : (preset?.filamentType ?? ""),
                            color: hex, side: side,
                            flow: context.selection.filamentVolumeMap.indices.contains(index) ? context.selection.filamentVolumeMap[index] : 0)
        }
    }

    // MARK: - Labels

    /// "Left" / "Right" from the bundled desktop layout (H2C), else a number.
    static func sideTitle(_ side: Int, printerModel: String?, count: Int = 2) -> String {
        let titles = StudioDesktopSettingsLayout.bundled?.extruderTitlesByPrinterModel[printerModel ?? ""] ?? []
        if titles.indices.contains(side - 1) {
            let title = titles[side - 1]
            for suffix in [" Extruder", " Nozzle"] where title.hasSuffix(suffix) { return String(title.dropLast(suffix.count)) }
            return title
        }
        if count == 2 { return side == left ? "Left" : "Right" }
        return "Nozzle \(side)"
    }

    static func otherSide(_ side: Int) -> Int { side == left ? right : left }

    static func diameter(_ context: Context, side: Int) -> Double? {
        let values = numbers(context.settings["nozzle_diameter"])
        return values.indices.contains(side - 1) ? values[side - 1] : context.printer?.nozzleDiameters.first
    }

    static func diameterText(_ value: Double?) -> String {
        guard let value else { return "–" }
        return String(format: "%g mm", value)
    }

    /// "hardened_steel" -> "hardened steel".
    static func nozzleTypeName(_ key: String) -> String {
        switch key {
        case "hardened_steel": return "hardened steel"
        case "stainless_steel": return "stainless steel"
        case "tungsten_carbide": return "tungsten carbide"
        case "brass": return "brass"
        case "E3D": return "E3D"
        default: return key.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// The nozzle type the profile assumes for a side (`nozzle_type`).
    static func nozzleType(_ context: Context, side: Int) -> String? {
        let values = (context.settings["nozzle_type"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return values.indices.contains(side - 1) && !values[side - 1].isEmpty ? values[side - 1] : nil
    }

    /// The flows set up on a side in Print setup, with how many hotends.
    static func configuredFlows(_ context: Context, side: Int) -> [StudioNozzleCount] {
        guard context.selection.nozzleConfiguration.indices.contains(side - 1) else { return [] }
        return context.selection.nozzleConfiguration[side - 1].filter { $0.count > 0 }
    }

    // MARK: - Limits

    /// Why `index` can't print on `side` with `flow`, in one short line; nil when it can.
    static func moveIssue(_ index: Int, to side: Int, flow: Int, context: Context) -> String? {
        let all = filaments(context)
        guard all.indices.contains(index) else { return "This filament is no longer in the project." }
        let filament = all[index]
        let name = filament.type.isEmpty ? "Filament \(filament.number)" : filament.type
        let model = context.printer?.printerModel
        let here = sideTitle(side, printerModel: model).lowercased()
        // filament_printable: bit (side - 1) set when the side may print it.
        let printable = integers(context.settings["filament_printable"])
        if printable.indices.contains(index), (printable[index] >> (side - 1)) & 1 == 0 {
            let other = otherSide(side)
            if (printable[index] >> (other - 1)) & 1 == 1 {
                return "\(name) prints only on the \(sideTitle(other, printerModel: model).lowercased()) nozzle."
            }
            return "\(name) can't print on the \(here) nozzle."
        }
        // required_nozzle_HRC against the side's nozzle type.
        let required = integers(context.settings["required_nozzle_HRC"])
        if required.indices.contains(index), required[index] > 0, let type = nozzleType(context, side: side),
           let hardness = context.rules.hardness(nozzleType: type), hardness > 0, abs(hardness) < abs(required[index]) {
            return "\(name) needs a harder nozzle than the \(here) \(nozzleTypeName(type)) nozzle."
        }
        // A configured hotend of that flow on the side.
        guard configuredFlows(context, side: side).contains(where: { $0.volumeType == flow }) else {
            return "The \(here) nozzle has no \(StudioNozzleFlow.label(flow)) hotend set up."
        }
        // The filament preset needs a variant for that nozzle (filament_extruder_variant).
        if let printer = context.printer, printer.nozzleCapabilities.indices.contains(side - 1),
           let variant = printer.nozzleCapabilities[side - 1].flows.first(where: { $0.value == flow })?.variant,
           let preset = context.preset(index), !preset.filamentExtruderVariants.isEmpty,
           !preset.filamentExtruderVariants.contains(variant) {
            return "\(name) has no \(StudioNozzleFlow.label(flow)) profile for the \(here) nozzle."
        }
        // nozzle_incompatibles.json: some filaments can't print with a nozzle size and flow.
        if let preset = context.preset(index), let diameter = diameter(context, side: side),
           context.rules.cannotPrint(alias: preset.alias, flow: flow, diameter: diameter) {
            return "\(preset.displayName) can't print with a \(diameterText(diameter)) \(StudioNozzleFlow.label(flow)) nozzle."
        }
        return nil
    }

    /// The flow a filament takes on `side`: its own when that works there,
    /// else the first configured flow it can use (desktop GetFilamentVolumeMaps:
    /// left uses the left nozzle's type; right keeps its sub-area).
    static func flow(for index: Int, on side: Int, context: Context) -> Int? {
        let current = context.selection.filamentVolumeMap.indices.contains(index) ? context.selection.filamentVolumeMap[index] : 0
        let options = configuredFlows(context, side: side).map(\.volumeType)
        let ordered = ([current] + options.sorted()).filter { options.contains($0) }
        return ordered.first { candidate in
            guard moveIssue(index, to: side, flow: candidate, context: context) == nil else { return false }
            return nozzleGroupIssue(moving(index, to: side, flow: candidate, context: context), context: context) == nil
        }
    }

    /// Why a filament can't move to the other side at all; nil when it can.
    static func blockedMove(_ index: Int, to side: Int, context: Context) -> String? {
        if flow(for: index, on: side, context: context) != nil { return nil }
        let current = context.selection.filamentVolumeMap.indices.contains(index) ? context.selection.filamentVolumeMap[index] : 0
        let candidates = [current] + configuredFlows(context, side: side).map(\.volumeType)
        for flow in candidates {
            if let issue = moveIssue(index, to: side, flow: flow, context: context) { return issue }
            if let issue = nozzleGroupIssue(moving(index, to: side, flow: flow, context: context), context: context) { return issue }
        }
        return "This filament can't print on that nozzle."
    }

    // MARK: - Modes

    struct ModeOption: Identifiable, Equatable {
        let mode: StudioFilamentMappingMode
        let title: String
        let detail: String
        /// Why it can't be chosen now; nil when it can.
        let reason: String?
        var id: String { mode.rawValue }
    }

    /// Desktop FilamentGroupPopup: Filament-Saving, Convenience, Quality (when
    /// the printer has different extruder types) and Custom.
    static func modes(_ context: Context, convenienceReason: String?) -> [ModeOption] {
        var result = [
            ModeOption(mode: .automatic, title: "Filament-Saving", detail: "Groups filaments to waste the least.", reason: nil),
            ModeOption(mode: .convenience, title: "Convenience", detail: "Groups filaments by what's loaded in the printer.", reason: convenienceReason),
        ]
        if context.printer?.mappingModes.contains(StudioFilamentMappingMode.quality.rawValue) == true {
            result.append(ModeOption(mode: .quality, title: "Quality", detail: "Groups filaments for print quality.", reason: nil))
        }
        result.append(ModeOption(mode: .custom, title: "Custom", detail: "You choose the nozzle for each filament.", reason: nil))
        result.append(ModeOption(mode: .customNozzles, title: "Custom nozzles", detail: "Choose which filaments share a nozzle.", reason: nil))
        return result
    }

    static func modeTitle(_ mode: StudioFilamentMappingMode) -> String {
        switch mode {
        case .automatic: return "Filament-Saving"
        case .convenience: return "Convenience"
        case .quality: return "Quality"
        case .custom: return "Custom"
        case .customNozzles: return "Custom nozzles"
        }
    }

    /// Convenience needs the printer's loaded filaments (desktop
    /// get_machine_sync_status): an H2C connected now, with its AMS reported.
    static func convenienceReason(inventory: Result<StudioPrinterSyncInventory, Error>?, projectPrinterModel: String?) -> String? {
        guard projectPrinterModel == nil || projectPrinterModel?.hasPrefix("Bambu Lab H2C") == true else {
            return "Convenience works with an H2C project."
        }
        switch inventory {
        case .success(let value) where !value.slots.isEmpty: return nil
        case .success: return "The printer reports no loaded filaments."
        default: return "A current filament report is needed. Check the connection in Device, then tap Sync in Prepare."
        }
    }

    // MARK: - Proposals

    /// Moving a filament switches an automatic grouping to Custom, starting
    /// from what the automatic grouping chose when an estimate has shown it.
    static func moving(_ index: Int, to side: Int, flow: Int, context: Context, actualSides: [Int]? = nil) -> ProfileSelection {
        var proposed = custom(context, actualSides: actualSides)
        guard proposed.filaments.indices.contains(index) else { return proposed }
        retarget(index, side: side, flow: flow, selection: &proposed)
        return proposed
    }

    static func switching(to mode: StudioFilamentMappingMode, context: Context, actualSides: [Int]? = nil) -> ProfileSelection {
        if mode == .custom || mode == .customNozzles {
            var proposed = custom(context, actualSides: actualSides)
            proposed.filamentMapMode = mode
            if mode == .customNozzles && context.selection.filamentMapMode != .customNozzles {
                // Preserve an already valid identity table (including sparse imported IDs).
                // Otherwise start with one group per side/flow, not one per filament.
                if nozzleGroupIssue(proposed, context: context) != nil {
                    var routes: [String: Int] = [:]
                    proposed.filamentNozzleMap = proposed.filaments.indices.map { index in
                        let key = "\(proposed.filamentMap[index]),\(proposed.filamentVolumeMap[index])"
                        if let id = routes[key] { return id }
                        let id = routes.count + 1; routes[key] = id; return id
                    }
                }
            }
            return proposed
        }
        var proposed = context.selection
        proposed.filamentMapMode = mode
        return proposed
    }

    /// Changes only the hotend type (flow) a filament uses on its side.
    static func choosingHotend(_ index: Int, flow: Int, context: Context, actualSides: [Int]? = nil) -> ProfileSelection {
        var proposed = custom(context, actualSides: actualSides)
        guard proposed.filamentVolumeMap.indices.contains(index) else { return proposed }
        retarget(index, side: proposed.filamentMap[index], flow: flow, selection: &proposed)
        return proposed
    }

    // MARK: - Logical nozzle groups

    struct LogicalGroup: Identifiable, Equatable {
        let id: Int
        let side: Int
        let flow: Int
        var filaments: [Int] // zero-based project filament indexes
    }

    static func logicalGroups(_ context: Context) -> [LogicalGroup] {
        let selection = context.selection
        guard selection.filamentNozzleMap.count == selection.filaments.count,
              selection.filamentMap.count == selection.filaments.count,
              selection.filamentVolumeMap.count == selection.filaments.count else { return [] }
        var result: [LogicalGroup] = []
        for index in selection.filaments.indices {
            let id = selection.filamentNozzleMap[index]
            if let group = result.firstIndex(where: { $0.id == id }) { result[group].filaments.append(index) }
            else { result.append(LogicalGroup(id: id, side: selection.filamentMap[index],
                                              flow: selection.filamentVolumeMap[index], filaments: [index])) }
        }
        return result
    }

    /// Checks the entire proposed table. A logical group is a side/flow identity,
    /// never a physical rack slot; two same-flow groups must stay distinct.
    static func nozzleGroupIssue(_ selection: ProfileSelection, context: Context) -> String? {
        guard selection.filamentMapMode == .customNozzles else { return nil }
        let count = selection.filaments.count
        guard selection.filamentNozzleMap.count == count, selection.filamentMap.count == count,
              selection.filamentVolumeMap.count == count,
              selection.filamentNozzleMap.allSatisfy({ $0 >= 0 && $0 <= Int(Int32.max) }) else {
            return "Put every filament in a nozzle group."
        }
        var identities: [Int: [Int]] = [:]
        var groups: [String: Set<Int>] = [:]
        var proposed = context; proposed.selection = selection
        for index in selection.filaments.indices {
            let side = selection.filamentMap[index], flow = selection.filamentVolumeMap[index]
            guard side >= 1, side <= proposed.nozzleCount else { return "Choose an available nozzle for every filament." }
            if let issue = moveIssue(index, to: side, flow: flow, context: proposed) { return issue }
            let id = selection.filamentNozzleMap[index], route = [side, flow]
            if let previous = identities[id], previous != route {
                return "A nozzle group can use only one side and hotend type."
            }
            identities[id] = route
            groups["\(side),\(flow)", default: []].insert(id)
        }
        for group in logicalGroups(proposed) {
            let available = configuredFlows(proposed, side: group.side).first { $0.volumeType == group.flow }?.count ?? 0
            if (groups["\(group.side),\(group.flow)"]?.count ?? 0) > available {
                return "The \(sideTitle(group.side, printerModel: proposed.printer?.printerModel).lowercased()) nozzle has only \(available) \(StudioNozzleFlow.label(group.flow)) hotend\(available == 1 ? "" : "s") set up. Join an existing group or change Print setup."
            }
        }
        return nil
    }

    /// nil means a new dedicated group; an existing group also supplies its
    /// side and flow. Unrelated identities are never renumbered or merged.
    static func assigningGroup(_ index: Int, to group: Int?, context: Context) -> ProfileSelection? {
        var proposed = context.selection
        guard proposed.filamentMapMode == .customNozzles, proposed.filaments.indices.contains(index),
              proposed.filamentNozzleMap.count == proposed.filaments.count,
              proposed.filamentMap.count == proposed.filaments.count,
              proposed.filamentVolumeMap.count == proposed.filaments.count else { return nil }
        if let group {
            guard let target = logicalGroups(context).first(where: { $0.id == group }) else { return nil }
            proposed.filamentMap[index] = target.side; proposed.filamentVolumeMap[index] = target.flow
            proposed.filamentNozzleMap[index] = group
        } else {
            let current = proposed.filamentNozzleMap[index]
            guard proposed.filamentNozzleMap.filter({ $0 == current }).count > 1 else { return proposed }
            proposed.filamentNozzleMap[index] = unusedGroupID(proposed.filamentNozzleMap)
        }
        return proposed
    }

    static func groupAssignmentIssue(_ index: Int, to group: Int?, context: Context) -> String? {
        guard let proposed = assigningGroup(index, to: group, context: context) else { return "This nozzle group is no longer available." }
        if group == nil && proposed == context.selection { return "This filament already has its own group." }
        return nozzleGroupIssue(proposed, context: context)
    }

    private static func unusedGroupID(_ ids: [Int]) -> Int {
        // There are at most 64 materials; this cannot overflow even with INT_MAX imports.
        let used = Set(ids)
        return (1...(ids.count + 1)).first { !used.contains($0) }!
    }

    private static func retarget(_ index: Int, side: Int, flow: Int, selection: inout ProfileSelection) {
        if selection.filamentMapMode == .customNozzles, selection.filamentNozzleMap.indices.contains(index),
           selection.filamentMap[index] != side || selection.filamentVolumeMap[index] != flow {
            let id = selection.filamentNozzleMap[index]
            if selection.filamentNozzleMap.filter({ $0 == id }).count > 1 {
                selection.filamentNozzleMap[index] = unusedGroupID(selection.filamentNozzleMap)
            }
        }
        selection.filamentMap[index] = side; selection.filamentVolumeMap[index] = flow
    }

    private static func custom(_ context: Context, actualSides: [Int]?) -> ProfileSelection {
        var proposed = context.selection
        let count = proposed.filaments.count
        while proposed.filamentMap.count < count { proposed.filamentMap.append(left) }
        while proposed.filamentVolumeMap.count < count { proposed.filamentVolumeMap.append(0) }
        if proposed.filamentMapMode.isAutomatic, let actualSides {
            for index in 0..<count where actualSides.indices.contains(index) && actualSides[index] > 0 && actualSides[index] != proposed.filamentMap[index] {
                let side = actualSides[index]
                var seeded = context; seeded.selection = proposed
                if let flow = flow(for: index, on: side, context: seeded) {
                    proposed.filamentMap[index] = side; proposed.filamentVolumeMap[index] = flow
                }
            }
        }
        if proposed.filamentMapMode != .customNozzles { proposed.filamentMapMode = .custom }
        return proposed
    }

    // MARK: - Vortek hotends

    struct HotendOption: Identifiable, Equatable {
        let flow: Int
        let diameter: Double?
        let material: String?
        /// Where they sit ("Toolhead", "Rack 2"…); empty when from Print setup.
        let positions: [String]
        /// How many Print setup counts (setup options only).
        let setupCount: Int?
        var id: String { "\(flow)|\(diameter.map { String($0) } ?? "")|\(material ?? "")" }
        var title: String {
            StudioNozzleFlow.label(flow) + (diameter.map { " · " + StudioNozzleGrouping.diameterText($0) } ?? "")
        }
        var detail: String {
            if let setupCount { return "\(setupCount) set up in Print setup" }
            let places = positions.joined(separator: ", ")
            return [places, material].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    /// The right nozzle's hotend types: the printer's own (toolhead and rack,
    /// grouped by type, size and material) when it reports them, else the
    /// hotends set up in Print setup. Only ones that exist.
    static func hotendOptions(_ context: Context, side: Int = right) -> [HotendOption] {
        if side == right, let hotends = context.rightHotends, !hotends.isEmpty {
            var groups: [String: (flow: Int, diameter: Double?, material: String?, positions: [String])] = [:]
            var order: [String] = []
            for hotend in hotends {
                guard let flow = hotend.flow else { continue }
                let key = "\(flow)|\(hotend.diameter.map { String($0) } ?? "")|\(hotend.material ?? "")"
                if groups[key] == nil { groups[key] = (flow, hotend.diameter, hotend.material, []); order.append(key) }
                groups[key]?.positions.append(hotend.position)
            }
            return order.compactMap { key in
                groups[key].map { HotendOption(flow: $0.flow, diameter: $0.diameter, material: $0.material, positions: $0.positions, setupCount: nil) }
            }
        }
        return configuredFlows(context, side: side).map {
            HotendOption(flow: $0.volumeType, diameter: diameter(context, side: side), material: nil, positions: [], setupCount: $0.count)
        }
    }

    /// One eligible option represents the stored logical flow in this menu.
    /// The project does not select a physical rack position or nozzle material.
    struct HotendMenuPresentation: Equatable {
        let value: String
        let currentOptionID: String?

        func isCurrent(_ option: HotendOption) -> Bool { currentOptionID == option.id }
    }

    static func hotendMenuPresentation(_ filament: Filament, options: [HotendOption],
                                       context: Context) -> HotendMenuPresentation {
        // Keep report order and the existing compatibility/unknown-data policy.
        // An incompatible same-flow record must not become the representative.
        let current = options.first {
            $0.flow == filament.flow && hotendIssue($0, filament: filament.index, context: context) == nil
        }
        return HotendMenuPresentation(value: current?.title ?? StudioNozzleFlow.label(filament.flow),
                                      currentOptionID: current?.id)
    }

    /// Why a filament can't use a hotend type; nil when it can.
    static func hotendIssue(_ option: HotendOption, filament index: Int, context: Context, side: Int = right) -> String? {
        if let size = option.diameter, let project = diameter(context, side: side), abs(size - project) > 0.001 {
            return "This hotend is \(diameterText(size)); the project uses \(diameterText(project))."
        }
        if option.flow > 1 { return "Choose \(StudioNozzleFlow.label(option.flow)) in Print setup." }
        if let issue = moveIssue(index, to: side, flow: option.flow, context: context) { return issue }
        let required = integers(context.settings["required_nozzle_HRC"])
        if required.indices.contains(index), required[index] > 0, let material = option.material,
           let hardness = context.rules.hardness(nozzleType: material.lowercased().replacingOccurrences(of: " ", with: "_")),
           hardness > 0, hardness < required[index] {
            return "This filament needs a harder hotend than \(material.lowercased())."
        }
        return nozzleGroupIssue(choosingHotend(index, flow: option.flow, context: context), context: context)
    }

    /// Reads hotends from the printer's report (StudioHotendsPage's source).
    static func hotends(from report: StudioHotendReport) -> (left: Hotend?, right: [Hotend]) {
        func reduce(_ hotend: StudioHotendReport.Hotend, position: String) -> Hotend? {
            guard hotend.condition == .normal else { return nil }
            let flow = hotend.nozzle.flowName.flatMap { name in StudioNozzleFlow.labels.first { $0.value == name }?.key }
            return Hotend(position: position, flow: flow, diameter: hotend.nozzle.diameter, material: hotend.nozzle.materialName)
        }
        // Physical 0 is the right toolhead, 1 the left; the rack serves the right.
        var right: [Hotend] = []
        if let toolhead = report.toolhead[0], let value = reduce(toolhead, position: "Toolhead") { right.append(value) }
        for index in report.rack.keys.sorted() {
            if let hotend = report.rack[index], let value = reduce(hotend, position: "Rack \(index + 1)") { right.append(value) }
        }
        let left = report.toolhead[1].flatMap { reduce($0, position: "Toolhead") }
        return (left, right)
    }

    // MARK: - Convenience Mode context

    /// The printer's loaded spools per logical extruder, as desktop
    /// PresetBundle::get_extruder_filament_info hands them to grouping.
    static func machineFilaments(_ slots: [StudioPrinterSyncSlot], catalog: ProfileCatalogState) -> [[[String: Any]]] {
        var result: [[[String: Any]]] = [[], []]
        for slot in slots {
            guard !slot.material.isEmpty, let color = StudioPrinterSync.normalizedColor(slot.color) else { continue }
            let tray: String
            if (0..<4).contains(slot.amsID), (0..<4).contains(slot.trayID) {
                tray = String(UnicodeScalar(65 + slot.amsID)!) + "\(slot.trayID + 1)"
            } else if slot.amsID >= 128, let letter = UnicodeScalar(65 + slot.amsID - 128) {
                tray = "HT-" + String(letter)
            } else { tray = "Ext" }
            var spool: [String: Any] = ["type": slot.material, "color": color, "tray": tray]
            if !slot.filamentID.isEmpty {
                spool["filament_id"] = slot.filamentID
                if let preset = catalog.filaments.first(where: { $0.filamentID == slot.filamentID }) {
                    spool["support"] = preset.device["filament_is_support"].map { $0.split(separator: ",").first == "1" } ?? false
                }
            }
            let extruder = slot.logicalExtruder - 1
            if result.indices.contains(extruder) { result[extruder].append(spool) }
        }
        return result.allSatisfy(\.isEmpty) ? [] : result
    }

    // MARK: - Estimates

    struct Estimate: Equatable {
        let seconds: Double
        let flushGrams: Double
        let flushChanges: Int
        let filamentChanges: Int
        /// The side each material printed on (0 unused).
        let sides: [Int]
    }

    enum EstimateState: Equatable {
        case idle
        case estimating
        case ready(Estimate)
        case unavailable(String)
    }

    static func estimateState(_ value: [String: Any]) -> EstimateState {
        guard value["available"] as? Bool == true else {
            let reason = (value["reason"] as? String).map(plainReason) ?? "No estimate for this grouping."
            return .unavailable(reason)
        }
        guard let seconds = (value["seconds"] as? NSNumber)?.doubleValue, seconds.isFinite, seconds >= 0 else {
            return .unavailable("No estimate for this grouping.")
        }
        return .ready(Estimate(seconds: seconds, flushGrams: (value["flush_g"] as? NSNumber)?.doubleValue ?? 0,
                               flushChanges: (value["flush_changes"] as? NSNumber)?.intValue ?? 0,
                               filamentChanges: (value["filament_changes"] as? NSNumber)?.intValue ?? 0,
                               sides: (value["sides"] as? [NSNumber])?.map(\.intValue) ?? []))
    }

    /// The core's slice errors as one short line for the estimate row.
    static func plainReason(_ text: String) -> String {
        if text.contains("is empty") || text.contains("No printable objects") { return "Add a model to this plate to see time and flush." }
        let first = text.split(whereSeparator: { $0 == "\n" }).first.map(String.init) ?? text
        return first.count > 140 ? String(first.prefix(137)) + "…" : first
    }

    static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }

    /// "+12 min · −3 g flush" compared with `baseline`; "Same time and flush" when equal.
    static func difference(_ current: Estimate, from baseline: Estimate) -> String {
        let minutes = Int(((current.seconds - baseline.seconds) / 60).rounded())
        let grams = Int((current.flushGrams - baseline.flushGrams).rounded())
        if minutes == 0 && grams == 0 { return "Same time and flush" }
        func signed(_ value: Int) -> String { value > 0 ? "+\(value)" : value < 0 ? "−\(-value)" : "±0" }
        let time = abs(minutes) >= 60 ? signed(minutes / 60) + " h " + "\(abs(minutes % 60)) min" : signed(minutes) + " min"
        return time + " · " + signed(grams) + " g flush"
    }

    /// Spoken form of `difference`.
    static func spokenDifference(_ current: Estimate, from baseline: Estimate) -> String {
        let minutes = Int(((current.seconds - baseline.seconds) / 60).rounded())
        let grams = Int((current.flushGrams - baseline.flushGrams).rounded())
        if minutes == 0 && grams == 0 { return "Same time and flush as before" }
        let time = minutes == 0 ? "same time" : "\(abs(minutes)) minutes \(minutes > 0 ? "longer" : "shorter")"
        let flush = grams == 0 ? "same flush" : "\(abs(grams)) grams \(grams > 0 ? "more" : "less") flush"
        return time + ", " + flush + " than before"
    }

    // MARK: - Parsing

    static func strings(_ text: String?) -> [String] {
        guard let text, !text.isEmpty else { return [] }
        return ProfileSelection.parseSerializedStrings(text)
    }

    static func integers(_ text: String?) -> [Int] {
        (text ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    static func numbers(_ text: String?) -> [Double] {
        (text ?? "").split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }
}
